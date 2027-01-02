import Foundation
import Testing
@testable import AppCore

struct AutonomyProtectedPathsTests {
    private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let list = repository.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)
    private let paths: AutonomyProtectedPaths
    init() throws { paths = try AutonomyProtectedPaths(url: Self.list) }

    @Test func everyEnforcementFileIsProtected() throws {
        #expect(paths.isThreeZone)
        let root = Self.repository.path + "/"
        let files = try #require(FileManager.default.enumerator(at: Self.repository.appendingPathComponent("Sources"), includingPropertiesForKeys: nil))
            .compactMap { ($0 as? URL)?.path }.filter { $0.hasSuffix(".swift") }
        // The files that declare these types decide what an agent may do or how a bad build is taken back.
        let redTypes: Set = ["ExternalSandboxPlan", "AgentPermissionProfile", "AccessPreset", "ProjectSecretFiles", "ProcessGroupTerminator",
                             "CapabilityLedger", "CoordinatorApprovalClassifier", "SettingsProposal", "AppStore", "TranscriptBlobCodec", "RcloneGoogleDriveTransport",
                             "SessionArchive", "ColdSessionOffloadManager", "AutonomyWatchdog",
                             "AutonomyProtectedPaths", "AutonomyPathZonePolicy", "AutonomyLedger", "AutonomyLaunchGate", "HostResourceConfig", "HostGitReadOnlyHandler",
                             "AssistantPolicy", "AssistantActionGate", "AssistantInvestigator", "AssistantEngine",
                             "AssistantEvalFixture", "AssistantEvalRig"]
        // `CodingWorkerRedaction` currently lives inside `CodingWorker.swift` (Yellow); extracting it to `CodingWorkerRedaction*.swift` promotes it to Red.
        let yellowTypes: Set = ["GitRunner", "CodingWorkerRedaction"]
        let types = redTypes.union(yellowTypes)
        let declaration = try Regex(#"(?m)^(?:public |package |final )*(?:struct|class|enum|actor) (\w+)\b"#)
        var missing = types
        for file in files {
            let declared = Set(try String(contentsOfFile: file, encoding: .utf8).matches(of: declaration).compactMap { $0.output[1].substring.map(String.init) })
            let matched = declared.intersection(types)
            guard !matched.isEmpty else { continue }
            missing.subtract(matched)
            let relative = String(file.dropFirst(root.count))
            let expected: AutonomyPathZone = matched.isDisjoint(with: redTypes) ? .yellow : .red
            #expect(paths.zone(for: relative) == expected, "\(relative)")
        }
        #expect(missing.isEmpty)
        for path in ["PERMISSIONS.md", "AGENTS.md", "Package.swift", "guides/permissions/protected-paths.json", "scripts/test.sh", "scripts/perf/deep/probe.py",
                     "ChatDirectoryRuntime/host_locks.py", "ChatDirectoryRuntime/host_resources.py", "ChatDirectoryRuntime/server.py", "Sources/AppUI/AppEntry.swift",
                     "Sources/AppCore/AppStore.swift", "Sources/AppCore/TranscriptBlobCodec.swift", "Sources/AppCore/RcloneGoogleDriveTransport.swift",
                     "Sources/AppCore/SessionArchive.swift", "Sources/AppCore/ColdSessionOffloadManager.swift",
                     "Sources/AppUI/AutonomySelfHealingEngine.swift", "WatchdogRuntime/switchboard-watchdog.sh",
                     ".github/workflows/web.yml", ".agents/skills/access-review/SKILL.md", "Tests/AppCoreTests/PermissionsDocSyncTests.swift",
                     "Tests/AppCoreTests/AutonomyProtectedPathsTests.swift", "Tests/AppUITests/AutonomyVerificationIsolationTests.swift",
                     "Assets/App.entitlements", "Info.plist"] {
            #expect(paths.zone(for: path) == .red, "\(path)")
        }
        for path in ["Sources/AppUI/AutonomyBacklogExecutor.swift", "Sources/AppCore/AutonomyConflictGraph.swift", "ChatDirectoryRuntime/backlog.py",
                     "Sources/AppUI/MobileRemoteHost.swift", "Sources/AppUI/WorkspaceModel+RemoteBacklog.swift", "Sources/AppCore/HandoffPlan.swift"] {
            #expect(paths.zone(for: path) == .yellow, "\(path)")
        }
        for path in ["Sources/AppUI/Sidebar.swift", "Sources/AppCore/Models.swift", "Sources/AppCore/MobileRemote.swift", "README.md", "docs/AGENTS.md",
                     "Web/src/scripts/a.ts", "Sources/AppCore/AppStoreHelper.swift"] {
            #expect(paths.zone(for: path) == .green && paths.pattern(covering: path) == nil, "\(path)")
        }
    }

    @Test func namesThatAPFSTreatsAsOneFileMatch() throws {
        for path in ["permissions.MD", "Scripts/build-app.sh", "SCRIPTS/x", "\u{17F}cripts/x", "s\u{212A}ills/x", "sources/appcore/APPSTORE.swift"] {
            #expect(paths.pattern(covering: path) != nil, "\(path)")
        }
        try withList(#"{"schemaVersion": 1, "patterns": ["Caf\u00e9/*.txt", "a/**/b?.md"]}"#) { paths in
            #expect(paths.pattern(covering: "cafe\u{301}/x.TXT") != nil)
            #expect(paths.pattern(covering: "CAFE\u{301}/deep/x.txt") == nil)
            #expect(paths.pattern(covering: "a/b1.md") != nil && paths.pattern(covering: "a/x/y/b1.md") != nil)
            #expect(paths.pattern(covering: "a/b.md") == nil && paths.pattern(covering: "x/a/b1.md") == nil)
        }
    }

    @Test func otherProjectsHaveAnEmbeddedListAndTheirOwnAdditions() async throws {
        let plain = try AutonomyProtectedPaths.universal(), own = try AutonomyProtectedPaths.universal(extraPatterns: ["infra/", "./deploy", "**/*.pem"])
        for path in [".github/workflows/ci.yml", ".gitlab-ci.yml", ".circleci/config.yml", "Jenkinsfile", ".buildkite/pipeline.yml", ".gitattributes", ".gitmodules",
                     ".husky/pre-commit", ".githooks/pre-push", "AGENTS.md", "claude.md", ".claude/settings.json", ".codex/rules/a", ".agents/skills/a/SKILL.md", ".mcp.json",
                     "ios/App.entitlements", "ios/App/Info.plist"] + BacklogHub.localCandidates {
            #expect(plain.pattern(covering: path) != nil, "\(path)")
        }
        for path in ["src/a.ts", "package.json", "README.md", ".github/CODEOWNERS"] { #expect(plain.pattern(covering: path) == nil, "\(path)") }
        for path in ["infra", "infra/a/b.tf", "Deploy/run.sh", "certs/a.pem"] { #expect(plain.pattern(covering: path) == nil && own.pattern(covering: path) != nil, "\(path)") }
        for pattern in ["", "  ", "/", ".", "a/../b"] {
            #expect(throws: AutonomyProtectedPaths.Failure.listInvalid, "\(pattern)") { try AutonomyProtectedPaths.universal(extraPatterns: ["ok", pattern]) }
        }
        #expect(throws: AutonomyProtectedPaths.Failure.listInvalid) { try AutonomyProtectedPaths(patterns: [], extraPatterns: ["ok"]) }
        #expect(try own.violations(inRawDiff: Data(":000000 120000 a b A\0infra/link\0".utf8)).map(\.reason) == [.protected(pattern: "infra/"), .symlink])
        // No commit of such a project holds the list, but the revision is still checked.
        try await plain.verify(against: String(repeating: "a", count: 40), in: "/nonexistent")
        await #expect(throws: AutonomyProtectedPaths.Failure.invalidRevision) { try await plain.verify(against: "HEAD", in: "/nonexistent") }
    }

    @Test func aListThatCannotBeReadFails() throws {
        #expect(throws: AutonomyProtectedPaths.Failure.listMissing) { try AutonomyProtectedPaths(url: nil) }
        #expect(throws: AutonomyProtectedPaths.Failure.listMissing) { try AutonomyProtectedPaths(url: URL(fileURLWithPath: "/nonexistent.json")) }
        for text in ["", "{}", #"{"schemaVersion": 3, "patterns": ["a"]}"#, #"{"schemaVersion": 1, "patterns": []}"#,
                     // Version 2 needs both lists, something red and no empty pattern.
                     #"{"schemaVersion": 2, "patterns": ["a"]}"#, #"{"schemaVersion": 2, "red": ["a"]}"#, #"{"schemaVersion": 2, "yellow": ["a"]}"#,
                     #"{"schemaVersion": 2, "red": [], "yellow": ["a"]}"#, #"{"schemaVersion": 2, "red": ["a", ""], "yellow": []}"#,
                     #"{"schemaVersion": 2, "red": ["a"], "yellow": [""]}"#, #"{"schemaVersion": 1, "red": ["a"], "yellow": []}"#] {
            #expect(throws: AutonomyProtectedPaths.Failure.listInvalid) { try withList(text) { _ in } }
        }
    }
    private func withList(_ text: String, _ body: (AutonomyProtectedPaths) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        try body(try AutonomyProtectedPaths(url: file))
    }

    // MARK: Three zones

    /// Historical `schemaVersion: 1` list from before Step 4B, kept so v2 never drops a protected pattern except the reviewed green exceptions.
    private static let v1Patterns = [
        "PERMISSIONS.md", "guides/permissions/**", ".agents/skills/access-review/**", "**/PermissionsDocSyncTests.swift",
        "**/ExternalSandbox*.swift", "**/AgentRoles*.swift", "**/AgentPermissions*.swift", "**/AgentCommandPolicy*.swift",
        "**/AccessPresets*.swift", "**/ProjectSecretFiles*.swift", "**/CapabilityLedger*.swift", "**/CoordinatorApprovalClassifier*.swift",
        "**/SettingsProposals*.swift", "**/CodingWorker.swift", "**/CodingWorkerRedaction*.swift", "**/ProcessGroupTerminator*.swift",
        "**/AgentClient.swift", "**/ClaudeIntegration.swift", "**/CodexIntegration.swift", "**/ACPIntegration.swift",
        "NonoRuntime/**", "SandboxRuntime/**", "ChatDirectoryRuntime/**", "MailRuntime/**", "UserChromeRuntime/**", "WatchdogRuntime/**",
        "**/AppRestart*.swift", "**/WorkspaceApp.swift", "**/AppStore.swift", "**/VerificationQueue*.swift", "**/GitRunner*.swift",
        "**/WorkspaceModel+ChatDirectory.swift", "**/Models.swift", "**/CoordinatorAccessHandling.swift", "**/CoordinatorEventRouter.swift",
        "**/CoordinatorWakeup*.swift", "**/CoordinatorAutomation.swift", "**/CoordinatorPlanControlHandling.swift",
        "**/CoordinatorChatControl*.swift", "**/HandoffPlan*.swift", "**/HandoffProposalHandling.swift", "**/AgentRuntimeEvents.swift",
        "**/BackgroundTaskWatch.swift", "**/TurnStallMonitoring.swift", "**/UserActivityClock.swift", "**/AppLog.swift",
        "**/RootSettingsView.swift", "**/SettingsView.swift", "**/Autonomy*.swift", "scripts/**", "AGENTS.md", "Skills/**", ".agents/**",
        "Package.swift", "Package.resolved", "**/*.entitlements", "**/Info.plist", "app-identity.json", ".github/**", ".gitattributes", ".gitmodules",
    ]
    static func live() throws -> AutonomyProtectedPaths { try AutonomyProtectedPaths(url: list) }
    static func zoned(red: [String]? = nil, yellow: [String]? = nil, yellowFirst: Bool = false) throws -> AutonomyProtectedPaths {
        let base = try live()
        func json(_ list: [String]) throws -> String { String(decoding: try JSONEncoder().encode(list), as: UTF8.self) }
        let keys = [#""red": "# + (try json(red ?? base.redPatterns)), #""yellow": "# + (try json(yellow ?? base.yellowPatterns))]
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(("{" + ((yellowFirst ? keys.reversed() : keys) + [#""schemaVersion": 2"#]).joined(separator: ", ") + "}").utf8).write(to: file)
        return try AutonomyProtectedPaths(url: file)
    }

    @Test func aListOfVersionOneAndEveryUniversalListAreRed() throws {
        try withList(#"{"schemaVersion": 1, "patterns": ["a/**", "b"]}"#) { one in
            #expect(!one.isThreeZone && one.redPatterns == ["a/**", "b"] && one.yellowPatterns.isEmpty && one.patterns == one.redPatterns)
            #expect(one.zone(for: "a/x") == .red && one.zone(for: "c") == .green)
        }
        let own = try AutonomyProtectedPaths.universal(extraPatterns: ["infra", "Autonomy*.swift"])
        #expect(!own.isThreeZone && own.yellowPatterns.isEmpty && own.redPatterns == AutonomyProtectedPaths.universalPatterns + ["infra", "Autonomy*.swift"])
        #expect(own.zone(for: "AGENTS.md") == .red && own.zone(for: "infra/a.tf") == .red && own.zone(for: "AutonomyX.swift") == .red && own.zone(for: "src/a.ts") == .green)
    }

    @Test func redWinsOverYellowWhateverTheOrder() throws {
        let both = "Sources/AppCore/CoordinatorApprovalClassifier.swift"
        for list in [paths, try Self.zoned(yellowFirst: true), try Self.zoned(red: paths.redPatterns.reversed(), yellow: paths.yellowPatterns.reversed(), yellowFirst: true)] {
            #expect(list.isThreeZone && list.patterns == list.redPatterns + list.yellowPatterns)
            #expect(list.zone(for: both) == .red && list.pattern(covering: both) == "**/CoordinatorApprovalClassifier*.swift" && list.yellowPattern(covering: both) == "**/Coordinator*.swift")
            #expect(list.zone(for: "Sources/AppCore/coordinatorautomation.swift") == .yellow && list.redPattern(covering: "Sources/AppCore/CoordinatorAutomation.swift") == nil)
            #expect(list.zone(for: "Sources/AppCore/Models.swift") == .green && list.zone(for: "Web/src/a.ts") == .green)
        }
        let found = try paths.violations(inRawDiff: Data(":100644 100644 a b M\0\(both)\0:000000 120000 a b A\0Sources/AutonomyX.swift\0".utf8))
        #expect(found.map(\.zone) == [.red, .yellow, .red] && found.map(\.isListed) == [true, true, false])
    }

    /// Paths of the repository that hold the patterns of the list, without build output.
    private static func files() throws -> [String] {
        let root = repository.path + "/"
        return try ["Sources", "Tests", "scripts", "guides", "Skills", ".agents", ".github", "NonoRuntime", "SandboxRuntime", "ChatDirectoryRuntime", "MailRuntime", "UserChromeRuntime",
                    "WatchdogRuntime"].flatMap { folder in
            // The isolated copies of the checks have every tracked folder; anything else is a wrong name here.
            try #require(FileManager.default.enumerator(at: repository.appendingPathComponent(folder), includingPropertiesForKeys: nil), "\(folder)")
                .compactMap { ($0 as? URL)?.path }.filter { $0.hasPrefix(root) }.map { String($0.dropFirst(root.count)) }
        }
    }

    @Test func theZonesKeepEverythingThatTheShippedListProtects() throws {
        #expect(paths.isThreeZone)
        let v1 = try AutonomyProtectedPaths(patterns: Self.v1Patterns, extraPatterns: [])
        let green: Set = ["**/Models.swift", "**/AgentRuntimeEvents.swift", "**/BackgroundTaskWatch.swift", "**/RootSettingsView.swift", "**/SettingsView.swift"]
        for pattern in v1.patterns {
            for path in [pattern.replacingOccurrences(of: "**/", with: "Sources/New/").replacingOccurrences(of: "**", with: "new/file").replacingOccurrences(of: "*", with: "New"),
                         pattern.replacingOccurrences(of: "**/", with: "").replacingOccurrences(of: "**", with: "file").replacingOccurrences(of: "*", with: "")] {
                #expect(v1.pattern(covering: path) != nil && (paths.zone(for: path) == .green) == green.contains(pattern), "\(pattern): \(path)")
            }
        }
        for file in try Self.files() {
            guard let pattern = v1.pattern(covering: file), paths.zone(for: file) == .green else { continue }
            #expect(v1.patterns(covering: file).allSatisfy(green.contains), "\(file) is green, but \(pattern) covers it")
        }
    }

    /// What decides about a candidate must not be changed by one: `verify-project.py`, the modules it loads and the scripts they start.
    @Test func everythingThatTheVerificationRunsIsRed() throws {
        #expect(paths.isThreeZone)
        let manager = FileManager.default
        func exists(_ path: String) -> Bool { manager.fileExists(atPath: Self.repository.appendingPathComponent(path).path) }
        /// The file of a module or of a script named without its folder.
        func located(_ name: String) -> String? { ["", "scripts/", "ChatDirectoryRuntime/"].map { $0 + name }.first(where: exists) }
        let importing = try Regex(#"(?m)^\s*(?:from|import)\s+(\w+(?:\s*,\s*\w+)*)"#)
        let sibling = try Regex(#"_load_sibling\('(\w+)'\)"#)
        let loading = try Regex(#"spec_from_file_location\([^)]*?([\w./-]+\.py)"#), script = try Regex(#"[\w./-]+\.(?:py|sh)\b"#)
        var modules: Set<String> = [], open = ["scripts/verify-project.py"], targets: Set<String> = []
        while let module = open.popLast() {
            guard modules.insert(module).inserted else { continue }
            let text = try String(contentsOf: Self.repository.appendingPathComponent(module), encoding: .utf8)
            let names = text.matches(of: importing).compactMap { $0.output[1].substring }.flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) + ".py" }
                + text.matches(of: sibling).compactMap { $0.output[1].substring.map { $0 + ".py" } }
            open += (names + text.matches(of: loading).compactMap { $0.output[1].substring.map(String.init) }).compactMap(located)
            targets.formUnion(text.matches(of: script).compactMap { $0.output[0].substring.map(String.init) }.compactMap(located))
        }
        // The scan itself works.
        #expect(modules.isSuperset(of: ["scripts/verification_queue.py", "scripts/verification_snapshot.py", "scripts/changelog.py", "scripts/app_identity.py",
                                        "ChatDirectoryRuntime/host_locks.py", "ChatDirectoryRuntime/host_resources.py"]), "\(modules)")
        #expect(targets.isSuperset(of: ["scripts/build-app.sh", "scripts/test.sh", "scripts/run-python-checks.py", "scripts/test-verification.py", "scripts/swift-task.py"]), "\(targets)")
        for path in modules.union(targets) { #expect(paths.zone(for: path) == .red, "\(path)") }
    }

    @Test func aDiffThatDoesNotParseFails() throws {
        #expect(try paths.violations(inRawDiff: Data()).isEmpty)
        for text in [":100644 100644 a b M\0README.md", ":100644 100644 a b M\0", ":100644 100644 a b R100\0a\0b\0", "100644 100644 a b M\0a\0", "x\0y\0"] {
            #expect(throws: AutonomyProtectedPaths.Failure.unreadableDiff, "\(text)") { try paths.violations(inRawDiff: Data(text.utf8)) }
        }
        let undecodable = try paths.violations(inRawDiff: Data(":000000 100644 a b A\0".utf8) + [0xFF, 0x61, 0])
        #expect(undecodable.map(\.reason) == [.unreadableName])
    }

    @Test func realCommitsAreChecked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let committed = root.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)
        try FileManager.default.createDirectory(at: committed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.list, to: committed)
        func git(_ arguments: String...) async throws -> String {
            let result = try await GitRunner().run(["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + arguments, in: root.path)
            #expect(result.succeeded, "\(arguments): \(result.errors)")
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func write(_ name: String, _ text: String = "text") throws { try Data(text.utf8).write(to: root.appendingPathComponent(name)) }
        func commit() async throws -> String {
            _ = try await git("add", "-A"); _ = try await git("commit", "-qm", "change")
            return try await git("rev-parse", "HEAD")
        }
        _ = try await git("init", "-q")
        try write("run.sh"); try write("plain.txt")
        let base = try await commit()

        try write("plain.txt", "changed"); try write("with space.txt")
        let clean = try await commit()
        #expect(try await paths.violations(from: base, to: clean, in: root.path).isEmpty)

        try write("agents.md")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("run.sh").path)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "plain.txt")
        _ = try await git("add", "-A")
        _ = try await git("update-index", "--add", "--cacheinfo", "160000,\(base),module")
        // A repository setting must not hide the submodule.
        _ = try await git("config", "diff.ignoreSubmodules", "all")
        let tree = try await git("write-tree")
        let found = try await paths.violations(from: base, to: tree, in: root.path)
        #expect(Set(found.map(\.path)) == ["agents.md", "link", "module", "run.sh"])
        for expected in [AutonomyProtectedPaths.Violation(path: "agents.md", reason: .protected(pattern: "AGENTS.md")), .init(path: "link", reason: .symlink),
                         .init(path: "module", reason: .submodule), .init(path: "run.sh", reason: .modeChange)] {
            #expect(found.contains(expected), "\(expected)")
        }

        for revision in ["HEAD", "--output=x", String(base.prefix(12))] {
            await #expect(throws: AutonomyProtectedPaths.Failure.invalidRevision) { try await paths.violations(from: revision, to: tree, in: root.path) }
        }
        // Another list in the starting commit stops the check.
        _ = try await git("reset", "-q", "--hard")
        try Data("{}".utf8).write(to: committed)
        let other = try await commit()
        await #expect(throws: AutonomyProtectedPaths.Failure.listDiffersFromCommit) { try await paths.violations(from: other, to: clean, in: root.path) }
    }
}
