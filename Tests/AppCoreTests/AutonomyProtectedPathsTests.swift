import Foundation
import Testing
@testable import AppCore

struct AutonomyProtectedPathsTests {
    private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let list = repository.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)
    private let paths: AutonomyProtectedPaths
    init() throws { paths = try AutonomyProtectedPaths(url: Self.list) }

    @Test func everyEnforcementFileIsProtected() throws {
        let root = Self.repository.path + "/"
        let files = try #require(FileManager.default.enumerator(at: Self.repository.appendingPathComponent("Sources"), includingPropertiesForKeys: nil))
            .compactMap { ($0 as? URL)?.path }.filter { $0.hasSuffix(".swift") }
        // The files that declare these types decide what an agent may do or how a bad build is taken back.
        let types = ["ExternalSandboxPlan", "AgentPermissionProfile", "AccessPreset", "ProjectSecretFiles", "ProcessGroupTerminator", "CodingWorkerRedaction",
                     "CapabilityLedger", "CoordinatorApprovalClassifier", "SettingsProposal", "GitRunner", "AppStore", "AutonomyWatchdog",
                     "AutonomyProtectedPaths", "AutonomyLedger"]
        let declaration = try Regex(#"(?m)^(?:public |package |final )*(?:struct|class|enum|actor) (\w+)\b"#)
        var missing = Set(types)
        for file in files {
            let declared = Set(try String(contentsOfFile: file, encoding: .utf8).matches(of: declaration).compactMap { $0.output[1].substring.map(String.init) })
            guard !declared.isDisjoint(with: types) else { continue }
            missing.subtract(declared)
            #expect(paths.pattern(covering: String(file.dropFirst(root.count))) != nil, "\(file)")
        }
        #expect(missing.isEmpty)
        for path in ["PERMISSIONS.md", "AGENTS.md", "Package.swift", "guides/permissions/protected-paths.json", "scripts/test.sh", "scripts/perf/deep/probe.py",
                     "WatchdogRuntime/switchboard-watchdog.sh", ".github/workflows/web.yml", ".agents/skills/access-review/SKILL.md",
                     "Tests/AppCoreTests/PermissionsDocSyncTests.swift", "Assets/App.entitlements", "Info.plist"] {
            #expect(paths.pattern(covering: path) != nil, "\(path)")
        }
        for path in ["Sources/AppUI/Sidebar.swift", "README.md", "docs/AGENTS.md", "Web/src/scripts/a.ts", "Sources/AppCore/AppStoreHelper.swift"] {
            #expect(paths.pattern(covering: path) == nil, "\(path)")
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
        for text in ["", "{}", #"{"schemaVersion": 2, "patterns": ["a"]}"#, #"{"schemaVersion": 1, "patterns": []}"#] {
            #expect(throws: AutonomyProtectedPaths.Failure.listInvalid) { try withList(text) { _ in } }
        }
    }
    private func withList(_ text: String, _ body: (AutonomyProtectedPaths) throws -> Void) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        try body(try AutonomyProtectedPaths(url: file))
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
