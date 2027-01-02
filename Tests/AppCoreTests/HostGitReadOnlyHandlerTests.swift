import Foundation
import Testing
@testable import AppCore

/// Real repositories: the rules depend on what git itself prints and accepts.
@Suite struct HostGitReadOnlyHandlerTests {
    private typealias Handler = HostGitReadOnlyHandler
    private static let secret = "hunter2-very-private"

    private final class Repo {
        let root: URL
        let projectID = UUID()
        init() async throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try await git("init", "-q", "--template=", "--initial-branch=main")
        }
        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult func git(_ arguments: String...) async throws -> String {
            let result = try await GitRunner(environment: ["GIT_CONFIG_GLOBAL": "/dev/null"])
                .run(["-c", "user.name=T", "-c", "user.email=t@example.com"] + arguments, in: root.path)
            try #require(result.succeeded, "\(arguments): \(result.errors)")
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func write(_ name: String, _ text: String) throws {
            let file = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        func remove(_ name: String) throws { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        @discardableResult func commit(_ message: String = "change") async throws -> String {
            try await git("add", "-A"); try await git("commit", "-qm", message)
            return try await git("rev-parse", "HEAD")
        }
        func scope(_ folder: String = "", verify: Bool = false) -> HostGitReadOnlyHandler.Scope {
            .init(projectID: projectID, repositoryPath: folder.isEmpty ? root.path : root.path + "/" + folder, verifyCloneIntegrity: verify)
        }
        func run(_ operation: HostGitReadOnlyHandler.Operation, rev: String? = nil, base: String? = nil, head: String? = nil, paths: [String]? = nil,
                 limit: Int? = nil, patch: Bool? = nil, folder: String = "") async throws -> HostGitReadOnlyHandler.Result {
            try await HostGitReadOnlyHandler.run(.init(projectID: projectID, operation: operation, rev: rev, baseRev: base, headRev: head, paths: paths,
                                                       limit: limit, includePatch: patch), scope: scope(folder))
        }
    }

    /// Long enough for git to see a rename or a copy.
    private static var env: String { (1...20).map { "SETTING_\($0)x = \(secret)-\($0)\n" }.joined() }

    private func refusal(_ body: () async throws -> Handler.Result) async -> Handler.Refusal? {
        do { _ = try await body(); return nil } catch { return error as? Handler.Refusal }
    }

    // MARK: Scope

    @Test func aScopeCoversOneEnabledProject() async throws {
        let first = try await Repo(), second = try await Repo()
        for repo in [first, second] { try repo.write("a.txt", "a"); try await repo.commit() }
        func project(_ repo: Repo) -> Project { var project = Project(path: repo.root.path); project.id = repo.projectID; return project }
        func status(_ repo: Repo) -> Handler.Request { .init(projectID: repo.projectID, operation: .status) }
        let both: Set<UUID> = [first.projectID, second.projectID]
        let scope = try #require(Handler.scope(for: project(first), enabledProjects: both, verifyCloneIntegrity: true))
        #expect(scope == .init(projectID: first.projectID, repositoryPath: first.root.path, verifyCloneIntegrity: true, enabledProjects: both))
        #expect(try await Handler.run(status(first), scope: scope).output == "## main")
        // The other project is enabled too, but this episode is not about it.
        #expect(await refusal { try await Handler.run(status(second), scope: scope) } == .foreignProject)

        for enabled in [[], [second.projectID]] as [Set<UUID>] {
            #expect(Handler.scope(for: project(first), enabledProjects: enabled) == nil)
            var stale = scope; stale.enabledProjects = enabled
            #expect(await refusal { try await Handler.run(status(first), scope: stale) } == .foreignProject)
        }
        var removed = project(first); removed.removed = true
        #expect(Handler.scope(for: removed, enabledProjects: both) == nil)
    }

    @Test func anotherProjectAndATamperedCloneAreRefused() async throws {
        let repo = try await Repo()
        try repo.write("a.txt", "a"); try await repo.commit()
        let status = Handler.Request(projectID: repo.projectID, operation: .status)
        #expect(await refusal { try await Handler.run(.init(projectID: UUID(), operation: .status), scope: repo.scope()) } == .foreignProject)
        var flagged = repo.scope(); flagged.isCloneTampered = true
        #expect(await refusal { try await Handler.run(status, scope: flagged) } == .cloneTampered("reported by the app"))

        let git = repo.root.appendingPathComponent(".git")
        #expect(Handler.cloneTampering(in: repo.root.path) == nil)
        #expect(try await Handler.run(status, scope: repo.scope(verify: true)).output == "## main")
        for (name, text) in [("objects/info/alternates", "/tmp"), ("info/grafts", "x"), ("info/attributes", "* diff=x"), ("info/sparse-checkout", "x"),
                             ("refs/replace/x", "x"), ("packed-refs", "x refs/replace/y"), ("modules/x", "x"), ("commondir", "x")] {
            try repo.write(".git/" + name, text)
            #expect(Handler.cloneTampering(in: repo.root.path) != nil, "\(name)")
            let top = name.hasPrefix("refs/replace") ? "refs/replace" : name.hasPrefix("modules") ? "modules" : name
            try FileManager.default.removeItem(at: git.appendingPathComponent(top))
        }
        let config = git.appendingPathComponent("config"), original = try Data(contentsOf: config)
        for extra in ["[filter \"x\"]\n\tclean = touch x\n", "[core]\n\tfsmonitor = x\n", "[include]\n\tpath = x\n", "[core] pager = x\n"] {
            try (original + Data(extra.utf8)).write(to: config)
            #expect(await refusal { try await Handler.run(status, scope: repo.scope(verify: true)) } != nil, "\(extra)")
        }
        try original.write(to: config)
        #expect(Handler.cloneTampering(in: repo.root.path) == nil)
        #expect(Handler.cloneTampering(in: repo.root.path + "/missing") != nil)
    }

    // MARK: Revisions

    @Test func onlyOneReachableCommitIsAccepted() async throws {
        let repo = try await Repo()
        try repo.write("a.txt", "a"); let first = try await repo.commit("first")
        try repo.write("a.txt", "b"); let second = try await repo.commit("second")
        let long = String(repeating: "a", count: 201)
        for rev in ["", long, "-p", "--output=x", "HEAD x", "HEAD\n", "HEAD\0", "HEAD:a.txt", ":a.txt", "HEAD~1..HEAD", "a//b", "HEAD@{1}", "^HEAD", "missing", "~1"] {
            #expect(await refusal { try await repo.run(.show, rev: rev) } == .invalidRevision(rev), "\(rev.debugDescription)")
        }
        let blob = try await repo.git("rev-parse", "HEAD:a.txt"), tree = try await repo.git("rev-parse", "HEAD^{tree}")
        try await repo.git("tag", "light-blob", blob); try await repo.git("tag", "-a", "-m", "t", "noted-blob", blob); try await repo.git("tag", "-a", "-m", "t", "v1", first)
        for (rev, type) in [(blob, "blob"), (tree, "tree"), ("HEAD^{tree}", "tree"), ("light-blob", "blob"), ("noted-blob", "blob")] {
            #expect(await refusal { try await repo.run(.show, rev: rev) } == .notACommit(revision: rev, objectType: type), "\(rev)")
            #expect(await refusal { try await repo.run(.diff, base: first, head: rev) } == .notACommit(revision: rev, objectType: type), "\(rev)")
            #expect(await refusal { try await repo.run(.log, rev: rev) } == .notACommit(revision: rev, objectType: type), "\(rev)")
        }
        for (rev, sha) in [("HEAD", second), ("main~1", first), ("v1", first), (String(second.prefix(10)), second), ("@", second)] {
            #expect(try await repo.run(.show, rev: rev).output.hasPrefix("commit \(sha)\n"), "\(rev)")
        }

        try await repo.git("update-ref", "refs/backup/old", first); try await repo.git("update-ref", "refs/switchboard/backup/x", first)
        try await repo.git("symbolic-ref", "refs/heads/alias", "refs/backup/old")
        for rev in ["refs/backup/old", "backup/old", "backup/old~0", "refs/backup/old^{commit}", "REFS/Backup/old", "switchboard/backup/x", "alias", "refs/heads/alias",
                    "main-worktree/refs/backup/old"] {
            #expect(await refusal { try await repo.run(.show, rev: rev) } == .blockedReference(rev), "\(rev)")
        }
        // git takes `refs/backup/old` for the short name that a branch shares with it.
        try await repo.git("update-ref", "refs/heads/backup/old", second)
        #expect(await refusal { try await repo.run(.show, rev: "backup/old") } == .blockedReference("backup/old"))
        #expect(try await repo.run(.show, rev: "refs/heads/backup/old").output.hasPrefix("commit \(second)"))
    }

    // MARK: Secrets

    @Test func namesOfSecretFiles() {
        for path in [".env", "a/.env.production", ".ENV", "a/.git/config", ".netrc", "b/.npmrc", "id_rsa", "ID_ed25519", "x/rclone.conf", ".ssh/known_hosts", "certs/a.pem",
                     ".env/inner", "\u{FF0E}env", ".e\u{200C}nv", ".env.\u{301}x", "\u{2024}env"] {
            #expect(Handler.isSecretPath(path), "\(path.debugDescription)")
        }
        for path in ["a.txt", ".env.example", ".gitignore", "environment.ts", "id_rsa.pub", "Sources/Key.swift"] { #expect(!Handler.isSecretPath(path), "\(path)") }
    }

    @Test func secretFilesAndTheirRenamesAndCopiesStayOut() async throws {
        let repo = try await Repo()
        try repo.write("a.txt", "plain-one\n"); try repo.write(".env", Self.env); try repo.write("sub/.env.local", Self.env)
        let first = try await repo.commit()
        let root = try await repo.run(.show, rev: first)
        #expect(root.output.contains("+plain-one") && !root.output.contains(Self.secret))
        #expect(root.omittedSecretFiles == [".env", "sub/.env.local"] && root.untrustedData)

        try await repo.git("mv", ".env", "benign.txt"); try repo.write("a.txt", "plain-two\n")
        let renamed = try await repo.commit()
        // With a path filter git itself would call `benign.txt` a new file.
        for paths in [nil, ["benign.txt"], ["benign.txt", "a.txt"]] as [[String]?] {
            for result in [try await repo.run(.diff, base: first, head: renamed, paths: paths), try await repo.run(.diff, base: renamed, head: first, paths: paths),
                           try await repo.run(.log, paths: paths, patch: true)] {
                #expect(!result.output.contains(Self.secret) && result.omittedSecretFiles.contains("benign.txt"))
                #expect(result.output.contains("plain-two") == (paths != ["benign.txt"]))
            }
        }
        #expect(!(try await repo.run(.show, rev: renamed).output.contains(Self.secret)))
    }

    @Test func aCopyOfAnUnchangedSecretFileStaysOut() async throws {
        let repo = try await Repo()
        try repo.write(".env", Self.env); try await repo.commit()
        try repo.write("copy.txt", Self.env)
        try await repo.git("config", "diff.renameLimit", "1"); try await repo.git("config", "diff.renames", "false")
        let copied = try await repo.commit()
        let copy = try await repo.run(.show, rev: copied)
        #expect(!copy.output.contains(Self.secret) && copy.omittedSecretFiles.contains("copy.txt"))
    }

    @Test func aChangeOfSecretFilesOnlyHasNoPatch() async throws {
        let repo = try await Repo()
        try repo.write("conf", "was a file\n"); let base = try await repo.commit()
        try repo.write(".env", Self.env); let only = try await repo.commit("only secrets")
        let shown = try await repo.run(.show, rev: only)
        #expect(shown.output.contains("only secrets") && !shown.output.contains("diff --git") && shown.omittedSecretFiles == [".env"])
        let diff = try await repo.run(.diff, base: base)
        #expect(diff.output.isEmpty && diff.omittedSecretFiles == [".env"])
        // `-- conf` would also name everything in the new folder.
        try repo.remove("conf"); try repo.write("conf/.env", Self.env + "MORE=1\n"); let folder = try await repo.commit()
        let replaced = try await repo.run(.show, rev: folder)
        #expect(!replaced.output.contains(Self.secret) && replaced.omittedSecretFiles.contains("conf/.env"))
    }

    @Test func pathsStayInsideTheProjectAndAreLiteral() async throws {
        let repo = try await Repo()
        try repo.write("a.txt", "one\n"); try repo.write("app/b.txt", "two\n"); try repo.write("app/.env", Self.env)
        let first = try await repo.commit("first")
        try repo.write("a.txt", "outer\n"); try repo.write("app/b.txt", "inner\n")
        try await repo.commit("second")
        for path in ["", "/etc/passwd", "../x", "a/../b", "./a", "a//b", "a\0b", String(repeating: "a", count: 1025)] {
            #expect(await refusal { try await repo.run(.diff, base: first, paths: [path]) } == .invalidPath(path), "\(path.prefix(20).debugDescription)")
        }
        for path in [".env", "app/.ENV", ".git/config", "app/id_rsa"] {
            #expect(await refusal { try await repo.run(.log, paths: [path]) } == .secretPathRequested(path), "\(path)")
        }
        #expect(try await repo.run(.diff, base: first, paths: [":(glob)**", "*.txt"]).output.isEmpty)
        let folder = try await repo.run(.diff, base: first, paths: ["app/"]).output
        #expect(folder.contains("+inner") && !folder.contains("+outer"))

        // A project in a folder of a larger repository sees only that folder.
        try repo.write("outside.txt", "x"); try repo.write("app/new.txt", "x"); try repo.write("app/.env.local", "x")
        let inner = try await repo.run(.diff, base: first, paths: ["b.txt"], folder: "app").output
        #expect(inner.contains("+inner") && !inner.contains("outer"))
        #expect(!(try await repo.run(.log, patch: true, folder: "app").output.contains("outer")))
        let status = try await repo.run(.status, folder: "app")
        #expect(status.output == "## main\n?? app/new.txt" && status.omittedSecretFiles == ["app/.env.local"])
    }

    @Test func repositorySettingsRunNoProgram() async throws {
        let repo = try await Repo()
        try repo.write("a.txt", "one\n"); try repo.write(".gitattributes", "*.txt diff=spy\n"); let first = try await repo.commit()
        try repo.write("a.txt", "two\n"); let second = try await repo.commit()
        let marker = repo.root.path + "-marker"
        defer { try? FileManager.default.removeItem(atPath: marker) }
        for key in ["diff.external", "diff.spy.command", "diff.spy.textconv", "core.pager", "core.fsmonitor", "gpg.program"] { try await repo.git("config", key, "touch '\(marker)'; true") }
        try await repo.git("config", "log.showSignature", "true"); try await repo.git("config", "color.ui", "always")
        let results = [try await repo.run(.status), try await repo.run(.log, patch: true), try await repo.run(.show, rev: second), try await repo.run(.diff, base: first)]
        #expect(!FileManager.default.fileExists(atPath: marker))
        for result in results.dropFirst() { #expect(result.output.contains("\n+two") && !result.output.contains("\u{1B}")) }
    }

    // MARK: Output

    @Test func outputIsRedactedBeforeItIsCut() async throws {
        let key = "sk-" + String(repeating: "A", count: 40)
        // The limit falls inside the key, whose first part alone would not look like one.
        let cut = Handler.finish(String(repeating: "x", count: Handler.maxOutputBytes - 8) + " " + key, truncated: false, omitted: [])
        #expect(cut.truncated && !cut.output.contains("sk-") && cut.output.utf8.count == Handler.maxOutputBytes)
        let wide = Handler.finish(String(repeating: "я", count: Handler.maxOutputBytes), truncated: false, omitted: [])
        #expect(wide.truncated && wide.output.utf8.count == Handler.maxOutputBytes && !wide.output.contains("\u{FFFD}"))
        #expect(!Handler.finish("short", truncated: false, omitted: []).truncated)

        let repo = try await Repo()
        try repo.write("a.txt", "key \(key)\n"); try await repo.commit("uses \(key)")
        for result in [try await repo.run(.show, rev: "HEAD"), try await repo.run(.log), try await repo.run(.log, patch: true)] {
            #expect(!result.output.contains(key) && result.output.contains(CodingWorkerRedaction.placeholder))
        }
        try repo.write("big.txt", String(repeating: "line of text\n", count: 60_000)); try await repo.commit()
        let big = try await repo.run(.show, rev: "HEAD")
        #expect(big.truncated && big.output.utf8.count <= Handler.maxOutputBytes)
    }

    @Test func logHasADefaultAndACeiling() async throws {
        let repo = try await Repo()
        for number in 1...12 { try await repo.git("commit", "-q", "--allow-empty", "-m", "c\(number)") }
        func count(_ limit: Int?) async throws -> Int { try await repo.run(.log, limit: limit).output.split(separator: "\n").count }
        #expect(try await count(nil) == Handler.defaultLogCount)
        #expect(try await count(0) == 1)
        #expect(try await count(1000) == 12)
        try await repo.git("checkout", "-q", "-b", "side", "HEAD~1"); try repo.write("s.txt", "side\n"); try await repo.commit()
        try await repo.git("checkout", "-q", "main"); try await repo.git("merge", "-q", "--no-ff", "-m", "merged", "side")
        let merge = try await repo.run(.show, rev: "HEAD")
        #expect(merge.output.contains("merged") && !merge.output.contains("diff --git") && merge.omittedSecretFiles.isEmpty)
    }

    // MARK: Mailbox

    @Test func mailboxAnswersEachValidRequestOnce() async throws {
        let repo = try await Repo()
        try repo.write("a.txt", "one\n"); try await repo.commit("hello")
        let box = repo.root.appendingPathComponent("box"), manager = FileManager.default
        try HostGitReadOnlyMailbox.writeScope(.init(projectID: repo.projectID, projectName: String(repeating: "\u{1}я", count: 4000)), to: box)
        func mode(_ name: String) throws -> Int? { try manager.attributesOfItem(atPath: box.appendingPathComponent(name).path)[.posixPermissions] as? Int }
        #expect(try mode("") == 0o700 && mode("scope.json") == 0o600)
        let stored = try Data(contentsOf: box.appendingPathComponent("scope.json"))
        #expect(stored.count <= 4096)
        #expect(try JSONDecoder().decode(HostGitReadOnlyMailbox.ScopeFile.self, from: stored).projectID == repo.projectID)

        func put(_ id: String, project: UUID? = nil, file: String? = nil, version: Int = 1, expires: Double = 60, padding: Int = 0) throws {
            let fields: [String: Any] = ["version": version, "id": id, "projectID": (project ?? repo.projectID).uuidString.lowercased(), "operation": "log",
                                         "expiresAt": Date().timeIntervalSince1970 + expires, "padding": String(repeating: "x", count: padding)]
            try JSONSerialization.data(withJSONObject: fields).write(to: box.appendingPathComponent((file ?? id) + ".request.json"))
        }
        try put("good"); try put("foreign", project: UUID()); try put("expired", expires: -1); try put("version", version: 2); try put("other", file: "renamed")
        try put("large", padding: HostGitReadOnlyMailbox.maximumRequestBytes)
        let target = repo.root.appendingPathComponent("target.json")
        try put("linked"); try manager.moveItem(at: box.appendingPathComponent("linked.request.json"), to: target)
        try manager.createSymbolicLink(at: box.appendingPathComponent("linked.request.json"), withDestinationURL: target)

        #expect(await HostGitReadOnlyMailbox.processPendingRequests(in: box, scope: repo.scope()) == 2)
        #expect(try manager.contentsOfDirectory(atPath: box.path).sorted() == ["foreign.response.json", "good.response.json", "scope.json"])
        #expect(manager.fileExists(atPath: target.path))
        func reply(_ id: String) throws -> HostGitReadOnlyMailbox.Reply {
            try JSONDecoder().decode(HostGitReadOnlyMailbox.Reply.self, from: Data(contentsOf: box.appendingPathComponent(id + ".response.json")))
        }
        let good = try reply("good"), foreign = try reply("foreign")
        #expect(good.ok && good.output?.contains("hello") == true && good.untrustedData && good.error == nil)
        #expect(!foreign.ok && foreign.output == nil && foreign.error == Handler.Refusal.foreignProject.message)
        #expect(try mode("good.response.json") == 0o600)
        #expect(await HostGitReadOnlyMailbox.processPendingRequests(in: box, scope: repo.scope()) == 0)

        let link = repo.root.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: box)
        #expect(throws: (any Error).self) { try HostGitReadOnlyMailbox.writeScope(.init(projectID: UUID(), projectName: "x"), to: link) }
        #expect(throws: (any Error).self) { try HostGitReadOnlyMailbox.writeReply(.init(id: "../x", ok: true), in: box) }
    }
}
