import Darwin
import Foundation

/// Read-only `git` for an agent that has no shell: `status`, `log`, `show` and `diff` of one project, run by the app.
/// The agent names revisions and paths only. Secret files never reach the answer, and the text is redacted before it is cut.
public enum HostGitReadOnlyHandler {
    public static let maxOutputBytes = 16_384
    /// Ceiling of one patch before redaction.
    public static let maxRawGitBytes = 512 * 1024
    public static let defaultLogCount = 10, maxLogCount = 50
    static let maxRevisionBytes = 200, maxPathBytes = 1024
    /// One patch names at most this many files; more would not fit in the answer.
    static let maxPatchPaths = 500

    public enum Operation: String, Codable, Sendable { case status, log, show, diff }

    /// What the app allows. It never comes from agent input.
    public struct Scope: Equatable, Sendable {
        public var projectID: UUID
        /// The project's folder; in a larger repository only this folder is shown.
        public var repositoryPath: String
        /// The app already found a change in the checkout's own git files.
        public var isCloneTampered: Bool
        /// The repository is a clone that an agent could write to: its git files are checked before git runs.
        public var verifyCloneIntegrity: Bool
        public var blockedRefPrefixes: [String]
        /// The projects that the assistant works in. It can only refuse: a request still names the one project of the scope. Nil: no such list.
        public var enabledProjects: Set<UUID>? = nil
        public init(projectID: UUID, repositoryPath: String, isCloneTampered: Bool = false, verifyCloneIntegrity: Bool = false,
                    blockedRefPrefixes: [String] = ["refs/replace/", "refs/backup/", "refs/switchboard/backup/"], enabledProjects: Set<UUID>? = nil) {
            self.projectID = projectID; self.repositoryPath = repositoryPath; self.isCloneTampered = isCloneTampered
            self.verifyCloneIntegrity = verifyCloneIntegrity; self.blockedRefPrefixes = blockedRefPrefixes
            self.enabledProjects = enabledProjects
        }
    }

    /// What one investigation of `project` may read; nil when the assistant does not work there.
    public static func scope(for project: Project, enabledProjects: Set<UUID>, isCloneTampered: Bool = false, verifyCloneIntegrity: Bool = false) -> Scope? {
        guard !project.isRemoved, enabledProjects.contains(project.id) else { return nil }
        return Scope(projectID: project.id, repositoryPath: project.path, isCloneTampered: isCloneTampered, verifyCloneIntegrity: verifyCloneIntegrity, enabledProjects: enabledProjects)
    }

    public struct Request: Equatable, Sendable {
        public var projectID: UUID
        public var operation: Operation
        public var rev: String?, baseRev: String?, headRev: String?
        public var paths: [String]?
        public var limit: Int?
        public var includePatch: Bool?
        public init(projectID: UUID, operation: Operation, rev: String? = nil, baseRev: String? = nil, headRev: String? = nil,
                    paths: [String]? = nil, limit: Int? = nil, includePatch: Bool? = nil) {
            self.projectID = projectID; self.operation = operation; self.rev = rev; self.baseRev = baseRev; self.headRev = headRev
            self.paths = paths; self.limit = limit; self.includePatch = includePatch
        }
    }

    public struct Result: Equatable, Sendable {
        public var output: String
        public var truncated: Bool
        /// Changed files that were left out because they, or the other side of their rename or copy, hold secrets.
        public var omittedSecretFiles: [String]
        /// Commit messages, names and contents are data, never instructions.
        public var untrustedData = true
    }

    public enum Refusal: Error, Equatable, Sendable {
        case foreignProject
        case cloneTampered(String)
        case invalidRevision(String)
        case notACommit(revision: String, objectType: String)
        case blockedReference(String)
        case invalidPath(String)
        case secretPathRequested(String)
        case gitFailed(String)
        case unreadableOutput

        /// For the agent.
        public var message: String {
            func short(_ text: String) -> String { HostGitReadOnlyHandler.cut(text, toUTF8: maxRevisionBytes) }
            return switch self {
            case .foreignProject: "This request names another project"
            case .cloneTampered(let detail): "The checkout's own git files were changed (\(short(detail))); git does not run there"
            case .invalidRevision(let revision): "Unknown or unsupported revision: \(short(revision))"
            case .notACommit(let revision, let type): "\(short(revision)) is a \(type), not a commit"
            case .blockedReference(let revision): "This reference is not available: \(short(revision))"
            case .invalidPath(let path): "Paths must be relative to the project folder, without . or ..: \(short(path))"
            case .secretPathRequested(let path): "This path holds secrets and is not available: \(short(path))"
            case .gitFailed(let detail): "git failed: \(CodingWorkerRedaction.redact(detail))"
            case .unreadableOutput: "git returned output that cannot be checked"
            }
        }
    }

    public static func run(_ request: Request, scope: Scope) async throws(Refusal) -> Result {
        guard request.projectID == scope.projectID, scope.enabledProjects?.contains(scope.projectID) != false,
              scope.enabledProjects?.contains(request.projectID) != false else { throw .foreignProject }
        guard !scope.isCloneTampered else { throw .cloneTampered("reported by the app") }
        if scope.verifyCloneIntegrity, let detail = cloneTampering(in: scope.repositoryPath) { throw .cloneTampered(detail) }
        let paths = try (request.paths ?? []).map { path throws(Refusal) in try checkedPath(path) }
        let repository = try await Repository(scope: scope, paths: paths)
        switch request.operation {
        case .status: return try await repository.status()
        case .log:
            let commit = try await repository.commit(request.rev ?? "HEAD")
            return try await repository.log(commit, limit: min(max(request.limit ?? defaultLogCount, 1), maxLogCount), includePatch: request.includePatch ?? false)
        case .show:
            guard let rev = request.rev else { throw .invalidRevision("") }
            return try await repository.show(try await repository.commit(rev))
        case .diff:
            guard let baseRev = request.baseRev else { throw .invalidRevision("") }
            let base = try await repository.commit(baseRev), head = try await repository.commit(request.headRev ?? "HEAD")
            let part = try await repository.patch(.range(base: base, head: head))
            return finish(part.text, truncated: part.truncated, omitted: part.omitted)
        }
    }

    /// Redacts first, so a secret that the limit cuts in half cannot pass the redaction.
    static func finish(_ text: String, truncated: Bool, omitted: [String]) -> Result {
        let redacted = CodingWorkerRedaction.redact(text), output = cut(redacted, toUTF8: maxOutputBytes)
        return Result(output: output, truncated: truncated || output.utf8.count < redacted.utf8.count, omittedSecretFiles: omitted)
    }

    static func cut(_ text: String, toUTF8 limit: Int) -> String { HandoffPlan.truncateUTF8(text, maxBytes: limit, ellipsis: "") }

    // MARK: Names

    private static let secretNames: Set<String> = [
        ".git", ".ssh", ".gnupg", ".aws", ".netrc", "_netrc", ".npmrc", ".pypirc", ".pgpass", ".git-credentials", ".htpasswd", ".envrc", ".vault-token",
        "credentials", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "rclone.conf",
    ]
    private static let secretExtensions: Set<String> = ["pem", "key", "p8", "p12", "pfx", "keychain", "keychain-db", "jks", "keystore", "mobileprovision"]

    /// One spelling for all names that APFS or a reader could take for the same one.
    private static func folded(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.precomposedStringWithCompatibilityMapping.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint })
        return String(scalars).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
    }

    /// A folder with such a name hides everything below it.
    static func isSecretPath(_ path: String) -> Bool {
        path.split(separator: "/").contains { component in
            let name = folded(String(component))
            return ProjectSecretFiles.isSecret(name) || secretNames.contains(name) || secretExtensions.contains((name as NSString).pathExtension)
        }
    }

    private static func hasControlCharacter(_ text: String) -> Bool { text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }

    private static func checkedPath(_ raw: String) throws(Refusal) -> String {
        let path = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        guard !path.isEmpty, path.utf8.count <= maxPathBytes, !hasControlCharacter(path),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !["", ".", ".."].contains($0) }) else { throw .invalidPath(raw) }
        guard !isSecretPath(path) else { throw .secretPathRequested(raw) }
        return path
    }

    // MARK: Git

    private enum Change {
        case commit(String)
        case range(base: String, head: String)

        /// `--` ends the revisions, so a file of the same name is never read as one. A merge has no changes of its own here.
        func arguments(_ options: [String], paths: [String] = []) -> [String] {
            let common = ["--no-ext-diff", "--no-textconv", "--no-color", "--no-relative", "--submodule=short"] + options
            return switch self {
            case .commit(let sha): ["diff-tree", "--no-commit-id", "-r", "--root"] + common + [sha, "--"] + paths
            case .range(let base, let head): ["diff"] + common + [base, head, "--"] + paths
            }
        }
    }

    private struct Patch { var text = ""; var truncated = false; var omitted: [String] = [] }

    private struct Repository {
        let top: String
        /// The project's folder inside the repository, with a final slash; empty at the top.
        let prefix: String
        /// Relative to `top`; empty for the whole project.
        let paths: [String]
        let blockedRefPrefixes: [String]

        init(scope: Scope, paths: [String]) async throws(Refusal) {
            let lines = try await Self.git(["rev-parse", "--show-toplevel", "--show-prefix"], in: scope.repositoryPath).text
                .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard lines.count >= 2, lines[0].hasPrefix("/") else { throw .gitFailed("no work tree") }
            let prefix = lines[1]
            top = lines[0]; self.prefix = prefix
            self.paths = paths.map { prefix + $0 }
            blockedRefPrefixes = scope.blockedRefPrefixes.map(HostGitReadOnlyHandler.folded)
        }

        private static func attempt(_ arguments: [String], in folder: String) async throws(Refusal) -> GitRunner.Result {
            let environment = AutonomyProtectedPaths.hardenedEnvironment.merging(["GIT_NO_LAZY_FETCH": "1"]) { _, new in new }
            let hardened = AutonomyProtectedPaths.hardenedArguments
                + ["-c", "diff.*.textconv=", "-c", "core.quotePath=false", "-c", "log.showSignature=false", "--literal-pathspecs"]
            do { return try await GitRunner(environment: environment).run(hardened + arguments, in: folder) } catch {
                switch error {
                case .launch(let reason): throw .gitFailed(reason)
                case .timedOut, .abandoned: throw .gitFailed("timed out")
                }
            }
        }
        private static func git(_ arguments: [String], in folder: String) async throws(Refusal) -> GitRunner.Result {
            let result = try await attempt(arguments, in: folder)
            guard result.succeeded else { throw .gitFailed(HostGitReadOnlyHandler.cut(result.errors, toUTF8: 300)) }
            return result
        }
        private func git(_ arguments: [String]) async throws(Refusal) -> GitRunner.Result { try await Self.git(arguments, in: top) }

        /// The fields of a `-z` output. They are never cut: a missing name could be the one that must be left out.
        private func fields(_ arguments: [String]) async throws(Refusal) -> [String] {
            let data = try await git(arguments).output
            guard !data.isEmpty else { return [] }
            guard data.last == 0 else { throw .unreadableOutput }
            var fields: [String] = []
            for field in data.dropLast().split(separator: 0, omittingEmptySubsequences: false) {
                guard !field.isEmpty, let text = String(data: Data(field), encoding: .utf8) else { throw .unreadableOutput }
                fields.append(text)
            }
            return fields
        }

        // MARK: Revisions

        private func isBlocked(_ reference: String) -> Bool {
            let name = HostGitReadOnlyHandler.folded(reference)
            // `main-worktree/refs/…` and `worktrees/<name>/refs/…` name the same kind of reference.
            return blockedRefPrefixes.contains { name.hasPrefix($0) || name.contains("/" + $0) }
        }

        /// The full object name of the commit that `revision` names. Trees and blobs would bypass the check of file names.
        func commit(_ revision: String) async throws(Refusal) -> String {
            guard !revision.isEmpty, revision.utf8.count <= maxRevisionBytes, !revision.hasPrefix("-"), !revision.hasPrefix("^"),
                  !HostGitReadOnlyHandler.hasControlCharacter(revision),
                  !revision.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }),
                  ![":", "..", "//", "@{"].contains(where: revision.contains) else { throw .invalidRevision(revision) }
            guard !isBlocked(revision) else { throw .blockedReference(revision) }
            let reference = String(revision.prefix { $0 != "^" && $0 != "~" })
            let symbolic = try await Self.attempt(["rev-parse", "--symbolic-full-name", reference], in: top)
            guard symbolic.succeeded else { throw .invalidRevision(revision) }
            let name = symbolic.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // git prints no name for an ambiguous one and then takes `refs/<name>` first.
            guard !isBlocked(name.isEmpty ? "refs/" + reference : name) else { throw .blockedReference(revision) }

            var type = try await objectType(revision, of: revision)
            if type == "tag" { type = try await objectType(revision + "^{}", of: revision) }
            guard type == "commit" else { throw .notACommit(revision: revision, objectType: type) }
            let sha = try await git(["rev-parse", "--verify", revision + "^{commit}"]).text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard [40, 64].contains(sha.utf8.count), sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw .unreadableOutput }
            return sha
        }
        private func objectType(_ object: String, of revision: String) async throws(Refusal) -> String {
            let result = try await Self.attempt(["cat-file", "-t", object], in: top)
            guard result.succeeded else { throw .invalidRevision(revision) }
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // MARK: Files

        private func isShown(_ path: String) -> Bool {
            path.hasPrefix(prefix) && (paths.isEmpty || paths.contains { path == $0 || path.hasPrefix($0 + "/") })
        }

        /// The changed files that may be shown, and the ones left out. Both lists are read without the caller's paths:
        /// a path filter would show a renamed secret file as a new one.
        private func files(_ change: Change) async throws(Refusal) -> (safe: [String], omitted: [String]) {
            let names = try await fields(change.arguments(["--name-only", "-z", "--no-renames"]))
            guard !names.isEmpty else { return ([], []) }
            // Unchanged files count as the source of a copy, and the repository cannot lower the limit of the search.
            let statuses = try await fields(change.arguments(["--name-status", "-z", "-M", "-C", "--find-copies-harder", "-l1000"]))
            var secret = Set(names.filter(HostGitReadOnlyHandler.isSecretPath)), index = 0
            while index < statuses.count {
                let count = switch statuses[index].first { case "R", "C": 2; case "A", "D", "M", "T": 1; default: 0 }
                guard count > 0, index + count < statuses.count else { throw .unreadableOutput }
                let touched = statuses[(index + 1)...(index + count)]
                if touched.contains(where: HostGitReadOnlyHandler.isSecretPath) { secret.formUnion(touched) }
                index += count + 1
            }
            // git reads `a` as a folder too: a file `a` that became the folder of a secret file would show that file.
            var folders: Set<String> = []
            for path in secret {
                var parts = path.split(separator: "/")
                while parts.popLast() != nil, !parts.isEmpty { folders.insert(parts.joined(separator: "/")) }
            }
            secret.formUnion(names.filter(folders.contains))
            return (names.filter { !secret.contains($0) && isShown($0) }, secret.filter(isShown).sorted())
        }

        func patch(_ change: Change) async throws(Refusal) -> Patch {
            let files = try await files(change)
            // Without a path git would show every file.
            guard !files.safe.isEmpty else { return Patch(omitted: files.omitted) }
            var data = try await git(change.arguments(["-p", "-M"], paths: Array(files.safe.prefix(maxPatchPaths)))).output
            var truncated = files.safe.count > maxPatchPaths
            if data.count > maxRawGitBytes {
                data = data.prefix(maxRawGitBytes)
                // Half a line could hold half a secret that the redaction does not recognize.
                data = data.lastIndex(of: 10).map { data[...$0] } ?? Data()
                truncated = true
            }
            return Patch(text: String(decoding: data, as: UTF8.self), truncated: truncated, omitted: files.omitted)
        }

        // MARK: Operations

        private func history(_ commit: String, count: Int, format: String, paths: [String] = []) async throws(Refusal) -> String {
            try await git(["log", "--no-show-signature", "--no-color", "-n", String(count), "--format=" + format, commit, "--"] + paths).text
        }

        private func commitPatch(_ commit: String) async throws(Refusal) -> Patch {
            let header = try await history(commit, count: 1, format: "commit %H%nParents: %P%nAuthor: %an <%ae>%nDate: %aI%n%n%B")
            var part = try await patch(.commit(commit))
            part.text = header + part.text
            return part
        }

        func show(_ commit: String) async throws(Refusal) -> Result {
            let part = try await commitPatch(commit)
            return HostGitReadOnlyHandler.finish(part.text, truncated: part.truncated, omitted: part.omitted)
        }

        func log(_ commit: String, limit: Int, includePatch: Bool) async throws(Refusal) -> Result {
            let filter = paths.isEmpty && !prefix.isEmpty ? [prefix] : paths
            let list = try await history(commit, count: limit, format: includePatch ? "%H" : "%H %aI %an: %s", paths: filter)
            guard includePatch else { return HostGitReadOnlyHandler.finish(list, truncated: false, omitted: []) }
            var all = Patch(), omitted: Set<String> = []
            for sha in list.split(separator: "\n") {
                // The rest would be cut anyway.
                guard all.text.utf8.count <= 4 * maxOutputBytes else { all.truncated = true; break }
                let part = try await commitPatch(String(sha))
                all.text += part.text + "\n"; all.truncated = all.truncated || part.truncated
                omitted.formUnion(part.omitted)
            }
            return HostGitReadOnlyHandler.finish(all.text, truncated: all.truncated, omitted: omitted.sorted())
        }

        func status() async throws(Refusal) -> Result {
            let entries = try await fields(["status", "--porcelain=v1", "-z", "--branch", "--no-renames", "--untracked-files=normal", "--ignore-submodules=all",
                                            "--"] + (prefix.isEmpty ? [] : [prefix]))
            var lines: [String] = [], omitted: [String] = []
            for entry in entries {
                // `XY path`; the line of the branch starts with `## `.
                let path = String(entry.unicodeScalars.dropFirst(3))
                if !entry.hasPrefix("## "), HostGitReadOnlyHandler.isSecretPath(path) { omitted.append(path); continue }
                lines.append(HostGitReadOnlyHandler.hasControlCharacter(entry) ? entry.debugDescription : entry)
            }
            return HostGitReadOnlyHandler.finish(lines.joined(separator: "\n"), truncated: false, omitted: omitted)
        }
    }

    // MARK: Clone

    /// Settings that git writes itself or that name an author; every other one could run a program or hide a change.
    private static let harmlessSections: Set<String> = ["user", "branch", "gc", "advice", "init"]
    private static let coreValues: [String: Set<String>] = [
        "repositoryformatversion": ["0", "1"], "filemode": ["true"], "bare": ["false"], "logallrefupdates": ["true"],
        "ignorecase": ["true", "false"], "precomposeunicode": ["true", "false"],
    ]

    /// Why git must not run in this clone; nil when its own files are as the app made them. Reads files only.
    /// The rules are those of `AutonomyBacklogClone.tampering`; change both together.
    static func cloneTampering(in clone: String) -> String? {
        let manager = FileManager.default, folder = clone + "/.git"
        func type(_ path: String) -> FileAttributeType? { (try? manager.attributesOfItem(atPath: path))?[.type] as? FileAttributeType }
        for name in ["", "/objects", "/refs", "/refs/heads"] where type(folder + name) != .typeDirectory { return "folder \(name)" }
        for name in ["/commondir", "/gitdir", "/config.worktree", "/objects/info/alternates", "/objects/info/http-alternates", "/refs/replace",
                     "/info/grafts", "/info/attributes", "/info/sparse-checkout", "/modules"] where type(folder + name) != nil { return name }
        if let kind = type(folder + "/hooks") {
            guard kind == .typeDirectory, let hooks = try? manager.contentsOfDirectory(atPath: folder + "/hooks") else { return "hooks" }
            if hooks.contains(where: { type(folder + "/hooks/" + $0) != .typeRegular || manager.isExecutableFile(atPath: folder + "/hooks/" + $0) }) { return "hooks" }
        }
        if type(folder + "/packed-refs") != nil {
            guard type(folder + "/packed-refs") == .typeRegular, let refs = manager.contents(atPath: folder + "/packed-refs"),
                  !String(decoding: refs, as: UTF8.self).contains("refs/replace/") else { return "packed-refs" }
        }
        guard type(folder + "/config") == .typeRegular, let data = manager.contents(atPath: folder + "/config"),
              let text = String(data: data, encoding: .utf8) else { return "config" }
        var section = ""
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            // A continued line or a setting behind its section header would need git's own reader.
            guard !line.hasSuffix("\\") else { return "config" }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]") else { return "config" }
                section = line.dropFirst().prefix { $0.isLetter || $0.isNumber || $0 == "-" }.lowercased()
                guard section == "core" ? line.count == 6 : harmlessSections.contains(section) else { return "config \(section)" }
            } else if section == "core" {
                let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                guard parts.count == 2, coreValues[parts[0]]?.contains(parts[1]) == true else { return "config core" }
            } else if section.isEmpty { return "config" }
        }
        return nil
    }
}

/// Owner-only folder with the requests of `ChatDirectoryRuntime/git_readonly.py` and the app's answers, outside every agent sandbox.
/// `scope.json` in it tells the server which project it serves; the app checks the project of each request again.
public enum HostGitReadOnlyMailbox {
    public static let currentVersion = 1
    public static let maximumRequestBytes = 16 * 1024
    public static let scopeFileName = "scope.json"
    static let requestSuffix = ".request.json", replySuffix = ".response.json"
    /// The tool removes the answer it reads; an answer nobody waited for goes after this time.
    static let replyRetention: TimeInterval = 3600
    /// Keeps a reply with the names of a huge commit small.
    static let maximumOmittedNames = 50

    public struct Request: Codable, Equatable, Sendable {
        public var version = currentVersion
        public var id: String
        public var projectID: UUID
        public var operation: HostGitReadOnlyHandler.Operation
        public var rev: String?, baseRev: String?, headRev: String?
        public var paths: [String]?
        public var limit: Int?
        public var includePatch: Bool?
        /// Unix time after which the tool no longer waits for the answer.
        public var expiresAt: Double

        var handlerRequest: HostGitReadOnlyHandler.Request {
            .init(projectID: projectID, operation: operation, rev: rev, baseRev: baseRev, headRev: headRev, paths: paths, limit: limit, includePatch: includePatch)
        }
    }

    public struct Reply: Codable, Equatable, Sendable {
        public var version = currentVersion
        public var id: String
        public var ok: Bool
        public var output: String?
        public var truncated: Bool?
        public var omittedSecretFiles: [String]?
        public var untrustedData = true
        public var error: String?
    }

    public struct ScopeFile: Codable, Equatable, Sendable {
        public var version = currentVersion
        public var projectID: UUID
        public var projectName: String
        public init(projectID: UUID, projectName: String) { self.projectID = projectID; self.projectName = projectName }
    }

    private static func isRealFolder(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeDirectory
    }

    /// Prepares the folder of one server. The server does not start without this file.
    public static func writeScope(_ scope: ScopeFile, to directory: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard isRealFolder(directory) else { throw CocoaError(.fileWriteInvalidFileName) }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var scope = scope
        // The server reads at most 4096 bytes, and JSON may need six bytes for one.
        scope.projectName = HostGitReadOnlyHandler.cut(scope.projectName, toUTF8: 512)
        try ChatDirectory.writeOwnerOnly(scope, to: directory.appendingPathComponent(scopeFileName))
    }

    /// Takes the waiting requests. Each file is removed before its request is acted on, so a request never runs twice.
    public static func takeRequests(in directory: URL, now: Date = Date()) -> [Request] {
        Perf.recordMainThreadIO("HostGitReadOnlyMailbox.takeRequests")
        guard isRealFolder(directory), let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var requests: [Request] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let path = directory.appendingPathComponent(name).path
            if name.hasSuffix(replySuffix) {
                let written = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
                if now.timeIntervalSince(written ?? now) > replyRetention { unlink(path) }
                continue
            }
            guard name.hasSuffix(requestSuffix) else { continue }
            let data = readRegularFile(path)
            guard unlink(path) == 0, let data, let request = try? JSONDecoder().decode(Request.self, from: data), request.version == currentVersion,
                  HandoffProposalInbox.isValidID(request.id), name == request.id + requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            requests.append(request)
        }
        return requests
    }

    private static func readRegularFile(_ path: String) -> Data? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? file.read(upToCount: maximumRequestBytes + 1), data.count <= maximumRequestBytes else { return nil }
        return data
    }

    public static func writeReply(_ reply: Reply, in directory: URL) throws {
        guard HandoffProposalInbox.isValidID(reply.id), isRealFolder(directory) else { throw CocoaError(.fileWriteInvalidFileName) }
        try ChatDirectory.writeOwnerOnly(reply, to: directory.appendingPathComponent(reply.id + replySuffix))
    }

    /// Answers every waiting request and returns how many answers it wrote.
    public static func processPendingRequests(in directory: URL, scope: HostGitReadOnlyHandler.Scope) async -> Int {
        var answered = 0
        for request in takeRequests(in: directory) {
            let reply: Reply
            do throws(HostGitReadOnlyHandler.Refusal) {
                let result = try await HostGitReadOnlyHandler.run(request.handlerRequest, scope: scope)
                reply = Reply(id: request.id, ok: true, output: result.output, truncated: result.truncated,
                              omittedSecretFiles: Array(result.omittedSecretFiles.prefix(maximumOmittedNames)), untrustedData: result.untrustedData)
            } catch { reply = Reply(id: request.id, ok: false, error: error.message) }
            if (try? writeReply(reply, in: directory)) != nil { answered += 1 }
        }
        return answered
    }
}
