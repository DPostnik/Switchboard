import Foundation
import Testing
@testable import AppCore

@Suite struct RunningBuildTests {
    @Test func appCodeIsWhatTheBuildScriptReads() {
        for path in ["Sources/AppUI/AppVersion.swift", "Package.swift", "VERSION", "scripts/build-app.sh", "Skills/verify-app/SKILL.md",
                     "BrowserRuntime/server.py", ".agents/skills/cross-review/SKILL.md", "scripts/app-version.py",
                     "ChatDirectoryRuntime/host_locks.py", "ChatDirectoryRuntime/host_resources.py",
                     "app-identity.json", "scripts/app_identity.py", "WatchdogRuntime/switchboard-watchdog.sh",
                     "guides/permissions/protected-paths.json"] {
            #expect(RunningBuild.isAppCode(path), "\(path)")
        }
        for path in ["docs/a.md", "README.md", "AGENTS.md", "CHANGELOG.md", "Tests/AppCoreTests/CoreTests.swift", "scripts/verify-project.py",
                     ".github/workflows/ci.yml", "Web/src/version.ts", "MailRuntime/README.md", "MailRuntime/test_server.py",
                     "UserChromeExtension/page.test.js", "guides/permissions/channel3-tools.md", "SourcesOther/a.swift", "scripts/test-app-version.py"] {
            #expect(!RunningBuild.isAppCode(path), "\(path)")
        }
    }

    /// The queue decides with `is_app_code` whether a change needs an install, so both lists must stay equal.
    @Test func appCodeListMatchesTheVerificationQueue() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/verify-project.py"), encoding: .utf8)
        func values(_ start: String, _ end: String) throws -> [String] {
            let from = try #require(script.range(of: start)).upperBound
            let to = try #require(script.range(of: end, range: from..<script.endIndex)).lowerBound
            return script[from..<to].matches(of: /'([^']+)'/).map { String($0.1) }
        }
        #expect(try values("\nAPP_CODE_DIRS = (", ")\n").sorted() == RunningBuild.appCodeFolders.sorted())
        #expect(try Set(values("\nAPP_CODE_FILES = frozenset((", "))\n")) == RunningBuild.appCodeFiles)
        #expect(RunningBuild.appCodeFiles.isSuperset(of: ["ChatDirectoryRuntime/host_locks.py", "ChatDirectoryRuntime/host_resources.py"]))
        #expect(script.contains(#"NOT_APP_CODE = re.compile(r'(?:^|/)(?:README\.md|test_[^/]+\.py|[^/]+\.test\.js)$')"#))
    }

    @Test func comparesCommitsOfARealRepository() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        @discardableResult func git(_ arguments: String...) async throws -> String {
            let result = try await GitRunner().run(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                                                    "-c", "core.hooksPath=/dev/null"] + arguments, in: repo.path)
            #expect(result.succeeded, "\(arguments): \(result.errors)")
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func commit(_ file: String, _ text: String) async throws -> String {
            try Data(text.utf8).write(to: repo.appendingPathComponent(file))
            try await git("add", ".")
            try await git("commit", "-q", "-m", file)
            return try await git("rev-parse", "HEAD")
        }
        func compare(_ build: String?, dirty: Bool = false, _ tip: String) async throws -> RunningBuild.Comparison {
            try await RunningBuild.compare(commit: build, dirty: dirty, tip: tip, repository: repo.path)
        }
        try await git("init", "-q", "-b", "main")
        let base = try await commit("Sources/a.swift", "1")
        #expect(try await RunningBuild.mainTip(repository: repo.path) == base)

        // A queue snapshot: the same change on the same parent, but another commit that `main` never contains.
        try await git("switch", "-q", "-c", "snapshot")
        let snapshot = try await commit("Sources/a.swift", "2")
        try await git("switch", "-q", "main")
        #expect(try await compare(snapshot, base) == .current) // Installed before publication.
        let notes = try await commit("notes.md", "n")
        #expect(try await compare(base, notes) == .current)
        #expect(try await compare(snapshot, notes) == .current)
        let published = try await commit("Sources/a.swift", "2")
        #expect(try await compare(snapshot, published) == .current) // Same app code, different tree and commit.
        #expect(try await compare(base, published) == .behind([published]))
        #expect(try await compare(String(base.prefix(8)), published) == .behind([published]))

        let other = try await commit("Sources/файл.swift", "x")
        let tests = try await commit("notes.md", "n2")
        #expect(try await compare(snapshot, tests) == .behind([other]))
        #expect(try await compare(base, tests) == .behind([other, published]))
        #expect(try await compare(tests, tests) == .current)
        #expect(try await RunningBuild.commits(from: published, to: tests, repository: repo.path) == [other, tests])

        #expect(try await compare(tests, dirty: true, tests) == .unknown)
        #expect(try await compare(nil, tests) == .unknown)
        #expect(try await compare("0123456789", tests) == .unknown)
        #expect(try await compare("--output=x", tests) == .unknown)
    }

    @Test func commonDirectoryIsSharedByLinkedWorktrees() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let repo = root.appendingPathComponent("repo"), worktree = root.appendingPathComponent("worktree")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for arguments in [["init", "-q", "-b", "main"], ["commit", "-q", "--allow-empty", "-m", "base"],
                          ["worktree", "add", "-q", "-b", "feature", worktree.path]] {
            let result = try await GitRunner().run(["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                                                    "-c", "core.hooksPath=/dev/null"] + arguments, in: repo.path)
            #expect(result.succeeded, "\(arguments): \(result.errors)")
        }
        let common = repo.appendingPathComponent(".git").standardizedFileURL.path
        #expect(try await RunningBuild.gitCommonDirectory(repository: repo.path) == common)
        #expect(try await RunningBuild.gitCommonDirectory(repository: worktree.path) == common)
        #expect(try await RunningBuild.gitCommonDirectory(repository: root.path) == nil)
    }

    @Test func missingCommitsStopAtTheBuildsOwnTree() {
        let log = "\u{1}c3 t3\n\nSources/b.swift\n\u{1}c2 t2\n\nSources/a.swift\n\u{1}c1 t1\n\nSources/a.swift\n"
        #expect(RunningBuild.missingCommits(log: log, buildTree: "t0", differing: ["Sources/a.swift", "Sources/b.swift"]) == ["c3", "c2", "c1"])
        #expect(RunningBuild.missingCommits(log: log, buildTree: "t2", differing: ["Sources/b.swift"]) == ["c3"])
        #expect(RunningBuild.missingCommits(log: log, buildTree: "t3", differing: []) == [])
    }

    // MARK: Who gets the message

    private func behind(activeChats: [String] = ["a"]) -> RunningBuildMemory {
        var memory = RunningBuildMemory()
        memory.note(tip: "t0", moved: [], behind: [], activeChats: [])
        memory.note(tip: "t1", moved: ["t1"], behind: ["t1"], activeChats: activeChats)
        return memory
    }
    private func facts(_ change: (inout RunningBuildMemory.ChatFacts) -> Void = { _ in }) -> (RunningBuildMemory.Owner) -> RunningBuildMemory.ChatFacts {
        var value = RunningBuildMemory.ChatFacts()
        change(&value)
        return { [value] _ in value }
    }

    @Test func wakesTheChatOncePerTip() throws {
        var memory = behind()
        #expect(memory.attribute(queueSettled: true) { _ in .none } == [])
        #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts()) == [.init(commit: "t1", chatID: "a")])
        #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts()).isEmpty)

        // The marker survives a restart, and `main` moving away and back does not repeat the message.
        memory = try JSONDecoder().decode(RunningBuildMemory.self, from: JSONEncoder().encode(memory))
        memory.note(tip: "t0", moved: [], behind: [], activeChats: ["a"])
        memory.note(tip: "t1", moved: ["t1"], behind: ["t1"], activeChats: ["a"])
        _ = memory.attribute(queueSettled: true) { _ in .none }
        #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts()).isEmpty)

        // Its next commit is a new tip; another chat's commit is not its business.
        memory.note(tip: "t2", moved: ["t2"], behind: ["t2", "t1"], activeChats: ["a", "b"])
        _ = memory.attribute(queueSettled: true) { _ in .chat("b") }
        #expect(memory.takeWakes(tip: "t2", canWake: true, facts: facts()) == [.init(commit: "t2", chatID: "b")])
    }

    @Test func anOwnerKeepsTheTimeItsCommitWasFirstSeen() throws {
        let first = Date(timeIntervalSince1970: 1_000.25), later = Date(timeIntervalSince1970: 2_000)
        var memory = RunningBuildMemory()
        memory.note(tip: "t0", moved: [], behind: [], activeChats: [], observedAt: first)
        memory.note(tip: "t1", moved: ["t1"], behind: ["t1"], activeChats: ["a"], observedAt: first)
        memory.note(tip: "t2", moved: ["t2"], behind: ["t2", "t1"], activeChats: ["b"], observedAt: later)
        #expect(memory.moves.map(\.observedAt) == [first, later])
        memory = try JSONDecoder().decode(RunningBuildMemory.self, from: JSONEncoder().encode(memory))
        _ = memory.attribute(queueSettled: true) { _ in .none }
        #expect(memory.owners == [.init(commit: "t1", chatID: "a", observedAt: first), .init(commit: "t2", chatID: "b", observedAt: later)])
        #expect(try JSONDecoder().decode(RunningBuildMemory.self, from: JSONEncoder().encode(memory)) == memory)
    }

    @Test func memoryOfAnOlderAppStillLoads() throws {
        let saved = #"{"mainTip":"t2","moves":[{"commit":"t2","activeChats":["b"]}],"owners":[{"commit":"t1","chatID":"a"}],"woken":["a:t0"]}"#
        var memory = try JSONDecoder().decode(RunningBuildMemory.self, from: Data(saved.utf8))
        #expect(memory.owners == [.init(commit: "t1", chatID: "a")])
        #expect(memory.attribute(queueSettled: true) { _ in .none } == [])
        #expect(memory.owners.map(\.observedAt) == [nil, nil])
    }

    @Test func uncertainCommitsWakeNobody() {
        for chats in [[], ["a", "b"]] {
            var memory = behind(activeChats: chats)
            #expect(memory.attribute(queueSettled: true) { _ in .none } == ["t1"])
            #expect(memory.owners.isEmpty && !memory.hasMoves)
        }
        // The queue published it for a chat the app does not know: the working chat is not the author.
        var memory = behind()
        #expect(memory.attribute(queueSettled: true) { _ in .unknownChat } == ["t1"])
        #expect(memory.owners.isEmpty)
        // The first look at `main` has nothing to compare with.
        var first = RunningBuildMemory()
        #expect(first.previousTip(before: "t1") == nil)
        first.note(tip: "t1", moved: [], behind: ["t1"], activeChats: ["a"])
        #expect(!first.hasMoves)
    }

    @Test func waitsForThePublicationRecord() {
        var memory = behind(activeChats: ["a", "b"])
        #expect(memory.attribute(queueSettled: false) { _ in .none } == [])
        #expect(memory.hasMoves)
        #expect(memory.attribute(queueSettled: false) { _ in .chat("b") } == [])
        #expect(memory.owners == [.init(commit: "t1", chatID: "b")])
    }

    @Test func holdsTheMessageAndSendsItLater() {
        var memory = behind()
        _ = memory.attribute(queueSettled: true) { _ in .none }
        #expect(memory.takeWakes(tip: "t1", canWake: false, facts: facts()).isEmpty) // A restart is pending.
        #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts { $0.isWorking = true }).isEmpty)
        #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts { $0.isInQueue = true }).isEmpty)
        #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts { $0.hasNewerBuild = true }).isEmpty)
        #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts()).count == 1)
    }

    @Test func dropsTheMessageWhenItIsNoLongerNeeded() {
        let changes: [(inout RunningBuildMemory.ChatFacts) -> Void] = [{ $0.requestedRestart = true }, { $0.isStopped = true }, { $0.isAvailable = false }]
        for change in changes {
            var memory = behind()
            _ = memory.attribute(queueSettled: true) { _ in .none }
            #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts(change)).isEmpty)
            #expect(memory.takeWakes(tip: "t1", canWake: true, facts: facts()).isEmpty)
        }
        // A restart loaded a build with the commit.
        var memory = behind()
        _ = memory.attribute(queueSettled: true) { _ in .none }
        memory.note(tip: "t1", moved: [], behind: [], activeChats: [])
        #expect(memory.owners.isEmpty)
    }
}
