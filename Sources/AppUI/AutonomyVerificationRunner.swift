import AgentContract
import AppCore
import CryptoKit
import Darwin
import Foundation

/// The candidate of one autonomous fix, named by git objects only.
struct AutonomyCandidate: Equatable, Sendable {
    let incidentID: UUID
    let baseSHA: String
    let tree: String
    let title: String
}
struct AutonomyStagedBuild: Equatable, Sendable {
    let bootNonce: String
    let batchID: String
    let bundleSHA256: String
    /// The runs whose changes the build contains; nil means all.
    var runIDs: Set<UUID>? = nil
}

enum AutonomyVerificationFailure: Error, Equatable, Sendable {
    /// The project does not allow this stage now; the text names what is missing.
    case notAllowed(String)
    /// The rights changed or autonomy was switched off while a stage ran.
    case revoked
    case boundary(String), git(String), files(String)
    case staleBase, tampered, queueBusy, noTests
    /// The installed Web/node_modules are not the ones of the change, and nothing may install others here.
    case nodeModulesMismatch
    /// Another batch took the release slot, or the remote could not be read. Both may pass.
    case slotDisplaced, remoteUnreachable
    case testsFailed(log: String), environmentFailure(status: Int32, log: String), commandFailed(status: Int32, log: String)
    case timedOut, processesAlive
    case bundle(String)
    /// The push may have reached the remote. Never repeat it without a look at the remote.
    case uncertain(String)

    /// The tests ran and speak against the change.
    var isAboutChange: Bool {
        switch self { case .testsFailed, .timedOut: true; default: false }
    }

    /// The end of the command's output, if there is one.
    var log: String {
        switch self {
        case .testsFailed(let log), .environmentFailure(_, let log), .commandFailed(_, let log): log
        default: ""
        }
    }

    /// Stable text for the ledger; never the output of a command.
    var code: String {
        switch self {
        case .notAllowed(let what): "not_allowed_" + what
        case .revoked: "revoked"
        case .boundary: "boundary_unavailable"
        case .git: "git_failed"
        case .files: "files_failed"
        case .staleBase: "stale_base"
        case .tampered: "git_folder_changed"
        case .queueBusy: "verification_queue_busy"
        case .noTests: "no_tests_selected"
        case .nodeModulesMismatch: "node_modules_mismatch"
        case .slotDisplaced: "slot_displaced"
        case .remoteUnreachable: "remote_unreachable"
        case .testsFailed: "tests_failed"
        case .environmentFailure: "environment_failure"
        case .commandFailed: "command_failed"
        case .timedOut: "timed_out"
        case .processesAlive: "processes_alive"
        case .bundle(let what): "bundle_" + what
        case .uncertain: "push_uncertain"
        }
    }
}

/// What an autonomous build does with the release slot of the verification queue.
enum AutonomySlotStep: Equatable, Sendable {
    case release(String), claim, renew

    static let ttl = 900
    func arguments(_ batchID: String) -> [String] {
        switch self {
        case .release(let reason): ["release-slot", batchID, "--reason", reason]
        case .claim: ["claim-autonomous-restart", batchID, "--ttl", String(Self.ttl)]
        case .renew: ["renew-slot", batchID, "--ttl", String(Self.ttl)]
        }
    }
}
enum AutonomySlotResult: Equatable, Sendable {
    case done
    /// Another batch has the slot.
    case displaced
    /// The batch was cancelled or failed, so it never gets the slot again.
    case unusable
    /// The scripts of the base commit do not know the step.
    case unsupported
    case failed

    init(status: Int32, log: String) {
        self = switch status {
        case 0: .done
        case 2: .unsupported
        case 3: log.contains(#""state": "unusable""#) ? .unusable : .displaced
        default: .failed
        }
    }
}

/// The commit `main` has on the remote, or why it is unknown. The text is for the log only.
enum RemoteMainResult: Equatable, Sendable { case commit(String), unreachable(String) }

/// What the engine needs from the verification; tests replace it.
@MainActor protocol AutonomyVerifying: AnyObject {
    func runTests(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String
    func build(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild
    func publish(_ candidate: AutonomyCandidate, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String
    /// Ends the running stage; a push that already started goes on, and its outcome counts as uncertain.
    func stop()
}

/// One run of the user's own check command on a copy of a commit.
struct AutonomyProjectCheck: Equatable, Sendable {
    let projectID: UUID
    /// The top folder of the repository, and the project's folder inside it.
    let repository: String
    let subfolder: String?
    let baseSHA: String
    /// Nil checks the unchanged commit.
    var tree: String?
    let command: String
    let prepareCommand: String?
    var environment: [String: String] = [:]
}

/// What the backlog executor needs from the verification; tests replace it.
@MainActor protocol AutonomyBacklogVerifying: AutonomyVerifying {
    /// `testsFailed` and `timedOut` speak about the command; `commandFailed` about the preparation of the base commit.
    func runProjectCheck(_ check: AutonomyProjectCheck) async throws(AutonomyVerificationFailure) -> String
    /// Builds through the project's own queue and returns the batch, which waits for its publication.
    func buildBranch(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String
    /// The tests and the production build of the Web app on the change.
    func runWebChecks(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String
    /// Like `buildBranch` for a change of the Web app alone: only its own checks run, and no app is built.
    func buildWebOnly(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String
    func publishBranch(_ candidate: AutonomyCandidate, batchID: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String
    func pushCommit(_ commit: String, to branch: String, repository: String) async throws(AutonomyVerificationFailure)
    /// One combined build of several runs on the same base. A run that the queue set aside is missing in the answer's `runIDs`.
    func buildTrain(_ candidates: [AutonomyCandidate], trainID: String) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild
    /// Publishes the batch of the train once and returns the commit of each run.
    func publishTrain(_ candidates: [AutonomyCandidate], trainID: String, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> [UUID: String]
    /// Takes an unpublished train and its tasks out of the queue, so that nothing continues it. `state` tells the queue how it ended.
    func discardTrain(_ trainID: String, state: String) async
}
extension AutonomyBacklogVerifying {
    func buildTrain(_ candidates: [AutonomyCandidate], trainID: String) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild { throw .notAllowed("train") }
    func publishTrain(_ candidates: [AutonomyCandidate], trainID: String, batchID: String, bundleSHA256: String,
                      gitIntegrity: String) async throws(AutonomyVerificationFailure) -> [UUID: String] { throw .notAllowed("train") }
    func discardTrain(_ trainID: String, state: String) async {}

    /// V1 of a release batch: tests the changes together, in the sandbox without network, signing and GitHub. After a failure it looks for
    /// the first change that breaks the ones before it, sets that aside, and always tests the rest together again.
    func verifyStack(_ candidates: [AutonomyCandidate], in repository: String) async throws(AutonomyVerificationFailure) -> AutonomyStackResult {
        var left = candidates, failed: [UUID: AutonomyStackFailure] = [:]
        while let base = left.first?.baseSHA {
            let tree = try await AutonomyGit.stack(left, in: repository)
            guard var failure = try await checkStack(tree, base: base, in: repository) else {
                return .init(passed: left.map(\.incidentID), tree: tree, failed: failed)
            }
            // The first `good` changes pass together, the first `bad` do not.
            var good = 0, bad = left.count
            while bad - good > 1 {
                let middle = (good + bad) / 2
                if let earlier = try await checkStack(try await AutonomyGit.stack(Array(left.prefix(middle)), in: repository), base: base, in: repository) {
                    bad = middle; failure = earlier
                } else { good = middle }
            }
            failed[left.remove(at: bad - 1).incidentID] = failure
        }
        return .init(passed: [], tree: candidates.first?.baseSHA ?? "", failed: failed)
    }
    /// What speaks against the change; any other failure is thrown. A change that no test covers, such as one of a script, passes.
    private func checkStack(_ tree: String, base: String, in repository: String) async throws(AutonomyVerificationFailure) -> AutonomyStackFailure? {
        let files = try await AutonomyGit.changedFiles(from: base, to: tree, in: repository).filter { !$0.hasPrefix("changelog.d/") }
        let candidate = AutonomyCandidate(incidentID: UUID(), baseSHA: base, tree: tree, title: "")
        if !AutonomyVerificationRunner.isWebOnlyDiff(files, changelogFragment: nil) {
            do { _ = try await runTests(candidate) } catch {
                if error.isAboutChange { return .parseFailure(code: error.code, stage: .swiftTests, log: error.log) }
                guard error == .noTests else { throw error }
            }
        }
        if AutonomyVerificationRunner.hasWebFiles(files) {
            do { _ = try await runWebChecks(candidate) } catch {
                guard error.isAboutChange else { throw error }
                return .parseFailure(code: error.code, stage: .ofWebChecks(log: error.log), log: error.log)
            }
        }
        return nil
    }
}

/// The part of the verification that failed. The raw values go to the authors of the changes.
enum AutonomyVerificationStage: String, Equatable, Sendable {
    case swiftTests = "swift_tests", webTests = "web_tests", webBuild = "web_build", swiftBuild = "swift_build", unknown

    /// `runWebChecks` runs the tests and then the build, and its failure names neither.
    static func ofWebChecks(log: String) -> Self {
        let clean = AutonomyStackFailure.withoutEscapes(log)
        if clean.split(whereSeparator: \.isNewline).contains(where: { $0.firstMatch(of: #/^\s*(?:FAIL|×)\s/#) != nil }) { return .webTests }
        let isBuild = clean.firstMatch(of: #/error TS\d+:|error during build|\bvite build\b|\[vite[:\]]/#) != nil
        return isBuild || AutonomyVerificationRunner.provesTests(clean) ? .webBuild : .webTests
    }
}

/// Why one change was set aside. The names come from the output of untrusted code and may enter a message to an agent, so every instance
/// holds only short, plain identifiers. `logTail` is the kept part of the output, see `extractFailureLog`. It is for a file, never for a message.
struct AutonomyStackFailure: Equatable, Sendable {
    static let maximumTests = 8, maximumLocations = 5, maximumIdentifier = 120
    let code: String
    let stage: AutonomyVerificationStage
    let failedTests: [String], compileLocations: [String]
    let logTail: String

    init(code: String, stage: AutonomyVerificationStage, failedTests: [String] = [], compileLocations: [String] = [], logTail: String = "") {
        self.code = code; self.stage = stage; self.logTail = logTail
        self.failedTests = Self.identifiers(failedTests, limit: Self.maximumTests)
        self.compileLocations = Self.identifiers(compileLocations, limit: Self.maximumLocations)
    }

    static func parseFailure(code: String, stage: AutonomyVerificationStage, log: String) -> Self {
        // Redacted as a whole: a secret cut out of its line no longer looks like one.
        let text = CodingWorkerRedaction.redact(withoutEscapes(log))
        var tests: [String] = [], webTests: [String] = [], locations: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            switch finding(in: line) {
            case .test(let name): tests.append(name)
            case .webTest(let name): webTests.append(name)
            case .location(let place): locations.append(place)
            case nil: break
            }
        }
        // Vitest names a test in its list and again, with the file, after `FAIL`.
        return .init(code: code, stage: stage, failedTests: tests.isEmpty ? webTests : tests, compileLocations: locations, logTail: text)
    }

    enum Finding: Hashable { case test(String), webTest(String), location(String) }
    /// The failed test or the compile error that a line names.
    static func finding(in line: Substring) -> Finding? {
        if let match = line.firstMatch(of: #/^\s*[✘◇]\s+Test\s+("(?:[^"\\]|\\.)*"|`[^`]+`\([^)]*\)|[^\s"`(]+\([^)]*\))\s+(?:with \d+ test cases? )?(?:failed|recorded an issue)\b/#) {
            return .test(String(match.1))
        } else if let match = line.firstMatch(of: #/^\s*Test Case '([^']+)' failed\b/#) {
            return .test(String(match.1))
        } else if let match = line.firstMatch(of: #/^\s*FAIL\s+(\S.*)$/#) {
            return .test(String(match.1))
        // pytest: "FAILED path::test - reason"; unittest: "FAIL: test (module.Class.test)".
        } else if let match = line.firstMatch(of: #/^\s*FAILED\s+(\S+::\S.*?)(?:\s+-\s.*)?$/#) {
            return .test(String(match.1))
        } else if let match = line.firstMatch(of: #/^\s*(?:FAIL|ERROR):\s+([\w.]+\s+\([^\s)]+\))/#) {
            return .test(String(match.1))
        } else if let match = line.firstMatch(of: #/^\s*×\s+(\S.*?)(?:\s+\d+(?:\.\d+)?\s?m?s)?\s*$/#) {
            return .webTest(String(match.1))
        // XCTest writes a failed assertion like a compiler error, with the test after it.
        } else if let match = line.firstMatch(of: #/^\s*(\S.*?\.swift):(\d+):(?:\d+:)?\s*error:(?!\s*-\[)/#) {
            return .location(relative(match.1) + ":" + match.2)
        } else if let match = line.firstMatch(of: #/^\s*([^\s(].*?\.[cm]?tsx?)(?:\((\d+),\d+\):|:(\d+):\d+ -)\s*error TS\d+/#) {
            return .location(relative(match.1) + ":" + (match.2 ?? match.3 ?? ""))
        }
        return nil
    }

    static func withoutEscapes(_ log: String) -> String { log.replacing(#/\u{1B}\[[0-9;?]*[A-Za-z]/#, with: "") }
    /// The path inside the repository: the folder of the checkout says nothing, and its length would push the file name out.
    private static func relative(_ path: Substring) -> String {
        guard path.hasPrefix("/") else { return String(path) }
        if let match = path.wholeMatch(of: #/.*?\/((?:Sources|Tests|Web)\/.+)/#) { return String(match.1) }
        return (String(path) as NSString).lastPathComponent
    }
    private static func identifiers(_ names: [String], limit: Int) -> [String] {
        var result: [String] = []
        for name in names where result.count < limit {
            if let safe = identifier(name), !result.contains(safe) { result.append(safe) }
        }
        return result
    }
    /// One line of plain ASCII without quotes, backticks or angle brackets; nil when no letter or digit is left.
    private static func identifier(_ name: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./:()[],+=#")
        let words = String(name.map { allowed.contains($0) ? $0 : " " }).split(separator: " ").joined(separator: " ")
        let short = words.prefix(maximumIdentifier).trimmingCharacters(in: .whitespaces)
        return short.contains { $0.isLetter || $0.isNumber } ? short : nil
    }
}

/// How the combined tests of several changes ended.
struct AutonomyStackResult: Equatable, Sendable {
    let passed: [UUID]
    /// All that passed on their common base.
    let tree: String
    /// The failure of each change that was set aside.
    let failed: [UUID: AutonomyStackFailure]
}

/// Host-side git for autonomous work. Settings of the repository can neither run a program nor change an answer.
enum AutonomyGit {
    static func run(_ arguments: [String], in directory: String, input: Data? = nil, environment: [String: String] = [:],
                    timeout: TimeInterval = 120) async throws(AutonomyVerificationFailure) -> Data {
        let runner = GitRunner(timeout: timeout, environment: AutonomyProtectedPaths.hardenedEnvironment.merging(environment) { _, new in new })
        let result: GitRunner.Result
        do { result = try await runner.run(AutonomyProtectedPaths.hardenedArguments + arguments, in: directory, input: input) }
        catch { throw .git("\(arguments.first ?? ""): \(error)") }
        guard result.succeeded else { throw .git("\(arguments.first ?? ""): \(result.errors.prefix(300))") }
        return result.output
    }
    static func text(_ arguments: [String], in directory: String, input: Data? = nil, environment: [String: String] = [:]) async throws(AutonomyVerificationFailure) -> String {
        line(try await run(arguments, in: directory, input: input, environment: environment))
    }
    static func changedFiles(from base: String, to tree: String, in repository: String) async throws(AutonomyVerificationFailure) -> [String] {
        String(decoding: try await run(["diff", "--name-only", "--no-renames", "--no-ext-diff", "--no-relative", "--ignore-submodules=none", "-z", base, tree, "--"], in: repository), as: UTF8.self)
            .split(separator: "\0").map(String.init)
    }
    private static func line(_ data: Data) -> String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }

    static func main(in repository: String) async throws(AutonomyVerificationFailure) -> String {
        line(try await run(["rev-parse", "--verify", "refs/heads/main^{commit}"], in: repository))
    }
    static let patchOptions = ["--binary", "--full-index", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-relative", "--no-color", "--src-prefix=a/", "--dst-prefix=b/"]
    static func patch(from base: String, to tree: String, in repository: String) async throws(AutonomyVerificationFailure) -> Data {
        try await run(["diff"] + patchOptions + [base, tree, "--"], in: repository)
    }
    /// The files of `worktree` as a tree, through a private index: the worker's own index and commits decide nothing.
    static func snapshot(of worktree: String, base: String) async throws(AutonomyVerificationFailure) -> String {
        try await withIndex { index async throws(AutonomyVerificationFailure) in
            _ = try await run(["read-tree", base], in: worktree, environment: index)
            _ = try await run(["add", "-A", "--", "."], in: worktree, environment: index)
            return line(try await run(["write-tree"], in: worktree, environment: index))
        }
    }
    /// The same change on a newer base; fails on a conflict. `source` is another repository that holds the change.
    static func rebase(_ tree: String, from base: String, onto newBase: String, in repository: String, source: String? = nil) async throws(AutonomyVerificationFailure) -> String {
        let change = try await patch(from: base, to: tree, in: source ?? repository)
        return try await withIndex { index async throws(AutonomyVerificationFailure) in
            _ = try await run(["read-tree", newBase], in: repository, environment: index)
            _ = try await run(["apply", "--cached", "--3way", "--whitespace=nowarn", "-"], in: repository, input: change, environment: index)
            return line(try await run(["write-tree"], in: repository, environment: index))
        }
    }
    /// Changes of one base on top of each other; fails when one does not fit.
    static func stack(_ candidates: [AutonomyCandidate], in repository: String) async throws(AutonomyVerificationFailure) -> String {
        guard var tree = candidates.first?.tree else { throw .files("candidate") }
        for next in candidates.dropFirst() { tree = try await rebase(next.tree, from: next.baseSHA, onto: tree, in: repository) }
        return tree
    }
    private static func withIndex(_ body: ([String: String]) async throws(AutonomyVerificationFailure) -> String) async throws(AutonomyVerificationFailure) -> String {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-index-" + UUID().uuidString).path
        defer { unlink(index); unlink(index + ".lock") }
        return try await body(["GIT_INDEX_FILE": index])
    }
    static let remoteMainTimeout: TimeInterval = 15
    static let remoteMainEnvironment = ["GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "https", "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
    /// Reads the remote `main` with the sign-in for github.com from the Keychain (user decision 2026-12-28). Only this app's own process
    /// does it, never an agent's sandbox. Git runs outside the repository with the address of `origin`: an agent can edit the
    /// repository's settings, and a proxy or a switched-off certificate check there would give the sign-in away.
    static func remoteMain(in repository: String) async -> RemoteMainResult { await remoteBranchTip("main", in: repository) }
    static func remoteBranchTip(_ branch: String, in repository: String) async -> RemoteMainResult {
        do {
            guard let address = try await remoteAddress(in: repository) else { return .unreachable("origin is not https") }
            let output = try await run(ExternalSandboxPlanner.gitKeychainPrepend(helper: ExternalSandboxPlanner.gitCredentialHelper()) + ["ls-remote", "--refs", "--", address, "refs/heads/" + branch],
                                       in: "/", environment: remoteMainEnvironment, timeout: remoteMainTimeout)
            let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
            guard lines.count == 1, let commit = lines[0].split(whereSeparator: \.isWhitespace).first else { return .unreachable("no " + branch) }
            return .commit(String(commit))
        } catch {
            AppLog.lifecycle.error("Remote main not readable: \(String(describing: error), privacy: .private)")
            return .unreachable(error.code)
        }
    }
    /// Nil unless `origin` is reached over https.
    static func remoteAddress(in repository: String) async throws(AutonomyVerificationFailure) -> String? {
        let address = line(try await run(["config", "--get", "remote.origin.url"], in: repository))
        return address.hasPrefix("https://") ? address : nil
    }
    /// One hash over the repository settings and hooks, which `git push` would run with the user's sign-in.
    static func integrity(of repository: String) throws(AutonomyVerificationFailure) -> String {
        let folder = URL(fileURLWithPath: repository).appendingPathComponent(".git"), manager = FileManager.default
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw .tampered }
        var hash = SHA256()
        for name in ["config", "config.worktree"] {
            let file = folder.appendingPathComponent(name).path
            guard lstat(file, &info) == 0 else { hash.update(data: Data("\(name) missing\0".utf8)); continue }
            guard info.st_mode & S_IFMT == S_IFREG, let data = manager.contents(atPath: file) else { throw .tampered }
            hash.update(data: Data("\(name) \(data.count)\0".utf8) + data)
        }
        let hooks = folder.appendingPathComponent("hooks")
        if lstat(hooks.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, let tree = try? AutonomyWatchdog.bundleSHA256(at: hooks) else { throw .tampered }
            hash.update(data: Data(tree.utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Verifies, builds and publishes a candidate in separate sandboxes, without any model. Each one is planned from the
/// project's settings at that moment, and a stage whose rights change while it runs is ended at once.
@MainActor final class AutonomyVerificationRunner: AutonomyBacklogVerifying {
    enum Stage: String, CaseIterable, Sendable {
        /// The candidate's own tests: untrusted code without network, signing, GitHub or the repository.
        case tests
        /// Trusted build scripts with the signing identity; no candidate code runs.
        case build
        /// The Web checks of the queue. They run code of the candidate beside the repository, so without signing, GitHub or network.
        case webBuild
        /// The only stage with GitHub.
        case publish
    }
    struct Sandbox: Hashable, Sendable {
        let launch: ExternalSandboxLaunch
        let blocksNetwork: Bool
        func command(_ executable: String, _ arguments: [String]) -> (executable: URL, arguments: [String]) {
            var command = launch.command(provider: URL(fileURLWithPath: executable), arguments: arguments)
            // A plan without domains leaves the network open, so the tests need nono's own switch.
            if blocksNetwork, let helper = command.arguments.firstIndex(of: launch.helper.executable.path) {
                command.arguments.insert("--block-net", at: helper + 2)
            }
            return command
        }
    }
    struct Command: Sendable {
        let stage: Stage
        let sandbox: Sandbox
        let executable: String
        let arguments: [String]
        let directory: String
        let timeout: TimeInterval
        var extraEnvironment: [String: String] = [:]
        /// False only for the push.
        var interruptible = true
    }
    struct Completion: Equatable, Sendable {
        let status: Int32
        /// The end of the output of a command that succeeded, the failures of one that did not.
        let log: String
        /// Whether the whole output proves tests that ran and passed; nil reads it from `log`.
        var provesTests: Bool?
    }

    static let testTimeout: TimeInterval = 2700, buildTimeout: TimeInterval = 3600, publishTimeout: TimeInterval = 300, projectCheckTimeout: TimeInterval = 900
    private weak var model: WorkspaceModel?
    private let project: () -> Project?
    /// Tests answer themselves instead of starting a process.
    var execute: (@MainActor (Command) async throws(AutonomyVerificationFailure) -> Completion)?
    /// A new value ends whatever ran before it.
    private var session = UUID()
    private(set) var isPushing = false
    private var stoppedWhilePushing = false
    /// Prepared copies of base commits, and the hash of each. Every sandbox may write to the app's cache folder, so a copy counts
    /// only while its files are the ones this start of the app prepared.
    var checkCache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Switchboard/autonomy-verify-cache", isDirectory: true)
    /// Shared SwiftPM cache checked before seeding a per-run cache from the repository's `.build/repositories`.
    var swiftPMCache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/org.swift.swiftpm", isDirectory: true)
    private var preparedCopies: [String: String] = [:]
    /// Warm checkouts with fixed paths: SwiftPM builds everything again when the path of a package changes.
    var verifySlotsRoot = AutonomyVerificationRunner.defaultCacheRoot().appendingPathComponent("autonomy-verify-slots", isDirectory: true)
    /// After this time without a free slot the check runs in a cold copy.
    var verifySlotWaitTimeout: TimeInterval = 30
    /// Slots in which a process may still write. They stay locked until the app ends.
    private static var abandonedLeases: [VerifySlotLease] = []

    init(model: WorkspaceModel, project: @escaping () -> Project?) { self.model = model; self.project = project }

    func stop() {
        if isPushing { stoppedWhilePushing = true } else { session = UUID() }
    }

    // MARK: - Sandboxes

    /// The rights of a stage out of the project's current settings; never more than the Developer role has there.
    static func profile(_ stage: Stage, for project: Project) throws(AutonomyVerificationFailure) -> AgentPermissionProfile {
        guard project.commandSandbox != false else { throw .notAllowed("command_sandbox") }
        let needed: String, others: Set<String>
        switch stage {
        case .build: needed = "apple-signing"; others = ["github"]
        case .webBuild: needed = "node"; others = ["apple-signing", "github"]
        case .tests, .publish: needed = "github"; others = ["apple-signing"]
        }
        var own = project
        own.keychainItems = nil; own.proxyCredentials = nil; own.sshTargets = nil
        guard stage != .tests else {
            guard let role = AgentRoleCatalog.internalRole(AgentRoleID.autonomyFixWorker) else { throw .notAllowed("role") }
            var result = role.profile(for: own)
            // The planner refuses a role without network; `Sandbox.blocksNetwork` closes it.
            result.network = true
            return result
        }
        guard own.accessPresets?.contains(needed) == true else { throw .notAllowed(needed) }
        own.accessPresets = own.accessPresets?.filter { !others.contains($0) }
        var result = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: own)
        guard case .project = result.filesystem, result.shell == .on, result.commandSandbox != nil else { throw .notAllowed("role") }
        result.filesystem = .project(extraRoots: [])
        result.mcpServers = nil; result.developmentEnvFiles = nil; result.audit = false
        result.commandSandbox?.unixSockets = nil
        // The user may also trust these commands one by one, outside the access sets.
        let refused = forbiddenCommands(stage)
        result.commandSandbox?.unsandboxed.removeAll { command in
            command.split(whereSeparator: \.isWhitespace).first.map { refused.contains(($0 as NSString).lastPathComponent) } ?? true
        }
        return result
    }

    static func sandbox(_ stage: Stage, project: Project, workspace: String, reads: [String], closed: [String], workerID: String,
                        opensNetwork: Bool = false, helper: Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>, resources: URL?) throws(AutonomyVerificationFailure) -> Sandbox {
        var project = project
        // A role may write to its project's folder; for the tests that is the copy, never the repository.
        if stage == .tests { project.path = workspace }
        let profile = try profile(stage, for: project)
        var input = ExternalSandboxPlanner.Input(project: workspace, profile: profile,
            providerHome: ExternalSandboxLocations.workers.appendingPathComponent(workerID + "/tmp", isDirectory: true),
            providerExecutable: URL(fileURLWithPath: "/usr/bin/env"), resources: resources, workerID: workerID)
        input.attachmentDirectories = []
        input.appServers = false
        input.extraReads = reads
        let plan: ExternalSandboxPlan
        switch ExternalSandboxPlanner.plan(input, helper: helper) {
        case .failure(let reason): throw .boundary(reason.description())
        case .success(let value): plan = value
        }
        guard case .success(let verified) = helper else { throw .boundary("helper") }
        // Whatever the settings say, no stage writes where the next one looks.
        let closed = closed.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        for grant in plan.grants where grant.mode == .allow || grant.mode == .allowFile {
            guard !closed.contains(where: { $0 == grant.path || $0.hasPrefix(grant.path + "/") || grant.path.hasPrefix($0 + "/") }) else { throw .notAllowed("folder") }
        }
        let mediated = Set(plan.commands.map(\.name))
        guard mediated.isDisjoint(with: forbiddenCommands(stage)) else { throw .notAllowed("command") }
        if stage == .build, !mediated.contains("codesign") { throw .notAllowed("apple-signing") }
        if stage == .publish, !mediated.contains("git") { throw .notAllowed("github") }
        return Sandbox(launch: .init(plan: plan, helper: verified), blocksNetwork: stage == .webBuild || stage == .tests && !opensNetwork)
    }
    private static func forbiddenCommands(_ stage: Stage) -> Set<String> {
        switch stage {
        case .tests, .webBuild: ["codesign", "security", "git", "gh"]
        case .build: ["git", "gh"]
        case .publish: ["codesign", "security"]
        }
    }

    private struct Workspace { let stage: Stage; let path: String; let reads: [String]; let workerID: String
        /// Only for the user's own preparation of an unchanged commit.
        var opensNetwork = false
        /// Where the command starts, when not in `path`.
        var directory: String?
        var extraEnvironment: [String: String] = [:]
    }
    private func currentProject() throws(AutonomyVerificationFailure) -> Project {
        guard let project = project() else { throw .notAllowed("project") }
        return project
    }
    private func sandbox(_ workspace: Workspace) throws(AutonomyVerificationFailure) -> Sandbox {
        guard let model else { throw .revoked }
        let project = try currentProject(), watchdog = model.autonomyWatchdog.watchdog.folder.path
        let closed = workspace.stage == .tests ? [project.path, model.autonomyWatchdog.dataFolder.path, model.hostBundle.bundle.path] : [watchdog]
        return try Self.sandbox(workspace.stage, project: project, workspace: workspace.path, reads: workspace.reads, closed: closed,
                                workerID: workspace.workerID, opensNetwork: workspace.opensNetwork, helper: model.proposalBoundaryHelper(), resources: model.proposalBoundaryResources)
    }

    // MARK: - Processes

    /// Runs one command to its end. The result is read only after every process of the stage is gone.
    private func run(_ workspace: Workspace, _ executable: String, _ arguments: [String], timeout: TimeInterval, session: UUID,
                     interruptible: Bool = true) async throws(AutonomyVerificationFailure) -> Completion {
        guard session == self.session, !Task.isCancelled else { throw .revoked }
        let command = Command(stage: workspace.stage, sandbox: try sandbox(workspace), executable: executable, arguments: arguments,
                              directory: workspace.directory ?? workspace.path, timeout: timeout, extraEnvironment: workspace.extraEnvironment, interruptible: interruptible)
        let completion = if let execute { try await execute(command) } else { try await start(command, workspace, session: session) }
        guard !interruptible || (session == self.session && !Task.isCancelled) else { throw .revoked }
        return completion
    }

    private func start(_ command: Command, _ workspace: Workspace, session: UUID) async throws(AutonomyVerificationFailure) -> Completion {
        let plan = command.sandbox.launch.plan, authority = plan.authority, settings = project()
        let label = "autonomy:" + plan.workerID, log = plan.worker.appendingPathComponent("output.log")
        let child = Process()
        defer { plan.removeWorkerFolder() }
        let pipe = Pipe()
        let writer: FileHandle
        do {
            try SandboxSharedFiles.write { try plan.materialize() }
            try Data().write(to: log)
            writer = try FileHandle(forWritingTo: log)
        } catch { throw .files(error.localizedDescription) }
        // A pipe keeps `plan.worker/output.log` outside the sandbox while letting runtimes such as Node 24
        // call `fstat(1/2)` without hitting Seatbelt `EPERM` on an ungranted vnode.
        child.standardOutput = pipe; child.standardError = pipe
        let reader = pipe.fileHandleForReading
        let drain = Task.detached(priority: .utility) {
            defer { try? reader.close(); try? writer.close() }
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                try? writer.write(contentsOf: chunk)
            }
        }
        let launch = command.sandbox.command(command.executable, command.arguments)
        child.executableURL = launch.executable; child.arguments = launch.arguments
        child.currentDirectoryURL = URL(fileURLWithPath: command.directory)
        child.standardInput = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "LOGNAME", "LANG", "SHELL"].contains($0.key) }
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment.merge(plan.environment) { _, new in new }
        environment.merge(command.extraEnvironment) { _, new in new }
        environment.merge(ProcessLabels.environment(chat: label)) { _, new in new }
        let testData = Self.isolatedTestData(for: command.stage, environment: environment, temporary: plan.temporary)
        if let testData { environment["SWITCHBOARD_DATA_ROOT"] = testData.path }
        child.environment = environment
        ProcessSweeper.shared.begin(chat: label)
        defer { ProcessSweeper.shared.end(chat: label) }
        do {
            if let testData { try FileManager.default.createDirectory(at: testData, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            try child.run()
            try? pipe.fileHandleForWriting.close()
        } catch {
            try? pipe.fileHandleForWriting.close()
            await drain.value
            throw .files(error.localizedDescription)
        }
        let group = child.processIdentifier, deadline = Date().addingTimeInterval(command.timeout)
        var failure: AutonomyVerificationFailure?, checked = settings
        while child.isRunning {
            let now = project()
            if now != checked {
                checked = now
                // Any other setting of the project may change without ending the stage.
                if (try? sandbox(workspace))?.launch.plan.authority != authority { failure = .revoked; break }
            }
            if command.interruptible, session != self.session || Task.isCancelled { failure = .revoked; break }
            if Date() > deadline { failure = .timedOut; break }
            // A cancelled task does not sleep; a push goes on without keeping the CPU busy.
            await Task.detached { try? await Task.sleep(for: .milliseconds(100)) }.value
        }
        guard await Self.confirmExit(of: child, group: group, label: label) else { throw .processesAlive }
        await drain.value
        if let failure { throw failure }
        let status = child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus
        return Completion(status: status, log: status == 0 ? Self.tail(log) : await Task.detached { Self.failureLog(log) }.value,
                          provesTests: command.stage == .tests ? await Task.detached { (try? Data(contentsOf: log)).map { Self.provesTests(String(decoding: $0, as: UTF8.self)) } ?? false }.value : nil)
    }
    /// The data folder of a test run without its own one. `scripts/swift-task.py` gives local runs the same layout.
    nonisolated static func isolatedTestData(for stage: Stage, environment: [String: String], temporary: URL) -> URL? {
        guard stage == .tests, environment["SWITCHBOARD_DATA_ROOT"] == nil else { return nil }
        return temporary.appendingPathComponent("switchboard-test-data/\(AppIdentity.dataDirName)", isDirectory: true)
    }
    /// Distinguishes runtime/sandbox startup crashes (e.g. `SIGABRT` before tests load, missing tool, `dyld` or `nono` errors)
    /// from genuine test or build failures so environment crashes never burn a worker attempt.
    nonisolated static func isEnvironmentFailure(_ completion: Completion) -> Bool {
        guard completion.status != 0 else { return false }
        let clean = completion.log.replacing(#/\u{1B}\[[0-9;]*m/#, with: "")
        let explicitMarkers = [
            "InitializeOncePerProcessInternal", "../src/node.cc:", "Abort trap:",
            "sandbox-exec: sandbox_apply", "nono: error", "dyld[", "dyld: Library not loaded",
            "env: npm: No such file or directory", "env: node: No such file or directory", "bad CPU type",
        ]
        if explicitMarkers.contains(where: clean.contains) { return true }
        // Fatal signal exits (128 + SIGILL/SIGTRAP/SIGABRT/SIGKILL/SIGBUS/SIGSEGV/SIGSYS) without any test or compiler output.
        let fatalSignalStatuses: Set<Int32> = [132, 133, 134, 137, 138, 139, 140]
        guard fatalSignalStatuses.contains(completion.status) else { return false }
        let testOrBuildMarkers = ["FAIL ", "AssertionError", "Expectation failed", "✘ Test", "Test Case ", "error: ", "failed | "]
        return !testOrBuildMarkers.contains(where: clean.contains) && clean.firstMatch(of: #/\bTS\d{4}:/#) == nil
    }
    nonisolated static func failure(for completion: Completion) -> AutonomyVerificationFailure {
        isEnvironmentFailure(completion) ? .environmentFailure(status: completion.status, log: completion.log) : .testsFailed(log: completion.log)
    }

    /// The summary of a test run with at least one test, from Swift Testing, XCTest or Vitest. XCTest calls the whole run `Selected tests` when it has a filter.
    nonisolated static func provesTests(_ output: String) -> Bool {
        var followsAggregate = false
        for line in output.split(whereSeparator: \.isNewline) {
            if line.contains("Test run with "), line.firstMatch(of: #/Test run with [1-9]\d* tests?\b/#) != nil { return true }
            if followsAggregate, line.firstMatch(of: #/Executed [1-9]\d* tests?, with 0 failures/#) != nil { return true }
            // A run with a failure names it first: "Tests  1 failed | 2 passed (3)".
            if line.contains("Tests"), line.replacing(#/\u{1B}\[[0-9;]*m/#, with: "").firstMatch(of: #/^\s*Tests\s+[1-9]\d* passed\b/#) != nil { return true }
            followsAggregate = line.contains("Test Suite 'All tests' passed") || line.contains("Test Suite 'Selected tests' passed")
        }
        return false
    }

    /// Ends what is left of the stage and returns true once nothing of it runs any more.
    static func confirmExit(of child: Process, group: Int32, label: String, limit: Duration = .seconds(15)) async -> Bool {
        ProcessGroupTerminator.terminate(group: group)
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            // The label also finds a process that left the group.
            let left = await Task.detached { ProcessTable.current().filter { $0.chat == label }.map(\.pid) }.value
            if !child.isRunning, killpg(group, 0) != 0, errno == ESRCH, left.isEmpty { return true }
            for pid in left where pid != group { kill(pid, SIGKILL) }
            await Task.detached { try? await Task.sleep(for: .milliseconds(200)) }.value
        }
        return false
    }

    static func tail(_ file: URL, limit: Int = AutonomyFixEvaluator.maximumLogBytes) -> String {
        suffix(CodingWorkerRedaction.redact(end(of: file, window: limit * 8)), limit)
    }
    /// A secret cut in half would no longer look like one, so a partial first line goes.
    private nonisolated static func end(of file: URL, window: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0, window = UInt64(window)
        try? handle.seek(toOffset: size > window ? size - window : 0)
        var data = (try? handle.readToEnd()) ?? Data()
        if size > window { data = data.firstIndex(of: UInt8(ascii: "\n")).map { data.suffix(from: $0 + 1) } ?? Data() }
        return String(decoding: data, as: UTF8.self)
    }
    private nonisolated static func suffix(_ text: String, _ limit: Int) -> String {
        String(decoding: text.utf8.suffix(limit).drop { $0 & 0xC0 == 0x80 }, as: UTF8.self)
    }

    nonisolated static let maximumFailureLogBytes = 24_576
    private nonisolated static let failureLogWindow = 4 * 1024 * 1024
    private nonisolated static let failureMarker = marker([
        #"^\s*✘\s"#, #"^\s*◇\s+Test\s.*\b(?:failed|recorded an issue)\b"#, "Issue recorded", "Expectation failed", "Test Case '[^']*' failed",
        #"(?:^|:)\s*(?:fatal )?error:"#, #"\berror TS\d"#, "error during build", #"^\s*(?:FAIL|×)\s"#, "AssertionError",
        #"\bFAILED\b"#, #"^\s*(?:FAIL|ERROR):\s"#, #"^\s*Traceback"#, "Fatal error:", "Abort trap:", "nono: error", "sandbox-exec: sandbox_apply", #"\bdyld[\[:]"#,
    ])
    private nonisolated static let passingMarker = marker([#"\bwith 0 failures\b"#, #"\b0 failed\b"#, #"^\s*[✔✓]\s"#, #"^\s*◇\s.*\bstarted\.?$"#])
    private nonisolated static func marker(_ patterns: [String]) -> NSRegularExpression? {
        // The patterns are constants; the tests cover them.
        try? NSRegularExpression(pattern: patterns.joined(separator: "|"))
    }

    /// What a failed command says about its failures, from the last 4 MiB of its output.
    nonisolated static func failureLog(_ file: URL, limit: Int = maximumFailureLogBytes) -> String {
        extractFailureLog(from: end(of: file, window: failureLogWindow), limit: limit)
    }
    /// A short output stays whole. Of a long one the failures stay with the lines around them, because passing tests may follow them.
    nonisolated static func extractFailureLog(from raw: String, limit: Int = maximumFailureLogBytes) -> String {
        let text = CodingWorkerRedaction.redact(AutonomyStackFailure.withoutEscapes(raw))
        guard text.utf8.count > limit else { return text }
        let lines = text.split(whereSeparator: \.isNewline)
        // `parseFailure` reads this many names of each kind. Their lines come first, so that many issues of one test cannot displace another test.
        let maximumNamed = 2 * AutonomyStackFailure.maximumTests + AutonomyStackFailure.maximumLocations
        var names: Set<AutonomyStackFailure.Finding> = [], tests = 0, webTests = 0, locations = 0
        var named: [Int] = [], failures: [Int] = []
        for (index, line) in lines.enumerated() {
            let string = String(line), range = NSRange(string.startIndex..., in: string)
            guard failureMarker?.firstMatch(in: string, range: range) != nil else { continue }
            let finding = AutonomyStackFailure.finding(in: line)
            guard finding != nil || passingMarker?.firstMatch(in: string, range: range) == nil else { continue }
            failures.append(index)
            guard let finding, names.insert(finding).inserted else { continue }
            let isRead: Bool
            switch finding {
            case .test: tests += 1; isRead = tests <= AutonomyStackFailure.maximumTests
            case .webTest: webTests += 1; isRead = webTests <= AutonomyStackFailure.maximumTests
            case .location: locations += 1; isRead = locations <= AutonomyStackFailure.maximumLocations
            }
            if isRead { named.append(index) }
        }

        let gap = "[...]", tailTitle = "--- Tail ---"
        var kept: [Int: String] = [:], left = limit
        func clipped(_ line: Substring) -> String {
            let maximum = limit / (maximumNamed + 1) - gap.utf8.count - 2
            guard line.utf8.count > maximum else { return String(line) }
            return String(decoding: line.utf8.prefix(max(0, maximum - 3)), as: UTF8.self).replacing(#/\u{FFFD}+$/#, with: "") + "…"
        }
        func keep(_ index: Int) {
            guard kept[index] == nil else { return }
            // Every line pays for a gap before it, whether it gets one or not.
            let line = clipped(lines[index]), cost = line.utf8.count + gap.utf8.count + 2
            if cost <= left { kept[index] = line; left -= cost }
        }
        named.forEach(keep)
        failures.forEach(keep)
        for index in failures { (max(0, index - 2)...min(lines.count - 1, index + 4)).forEach(keep) }
        guard let last = kept.keys.max() else { return suffix(text, limit) }

        var result: [String] = [], previous = -1
        for index in kept.keys.sorted() {
            if index != previous + 1 { result.append(gap) }
            result.append(kept[index] ?? "")
            previous = index
        }
        left -= tailTitle.utf8.count + 1
        var tail: [String] = []
        for index in stride(from: lines.count - 1, to: max(last, lines.count - 21), by: -1) {
            let line = clipped(lines[index])
            guard line.utf8.count + 1 <= left else { break }
            tail.append(line); left -= line.utf8.count + 1
        }
        if !tail.isEmpty { result += [tailTitle] + tail.reversed() }
        return result.joined(separator: "\n")
    }

    // MARK: - Files

    private static func createFolder(_ url: URL) throws(AutonomyVerificationFailure) {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch { throw .files(error.localizedDescription) }
    }
    static func extract(_ paths: [String], of commit: String, from repository: String, to folder: URL) async throws(AutonomyVerificationFailure) {
        let archive = try await AutonomyGit.run(["--literal-pathspecs", "archive", "--format=tar", commit, "--"] + paths, in: repository)
        try createFolder(folder)
        // With `-m` each file gets the current time, so a warm build also notices a file that returns to an older text.
        let tar = GitRunner(executable: "/usr/bin/tar", timeout: 120, passesDirectoryFlag: false)
        guard let result = try? await tar.run(["-xmf", "-"], in: folder.path, input: archive), result.succeeded else { throw .files("tar") }
    }
    static let requiredScriptPaths = ["scripts", "app-identity.json"]
    static let optionalScriptPaths = ["ChatDirectoryRuntime/host_locks.py", "ChatDirectoryRuntime/host_resources.py"]

    static func existingPaths(_ paths: [String], in commit: String, repository: String) async throws(AutonomyVerificationFailure) -> [String] {
        guard !paths.isEmpty else { return [] }
        let output = try await AutonomyGit.run(["ls-tree", "--name-only", "-z", commit, "--"] + paths, in: repository)
        return String(decoding: output, as: UTF8.self).split(separator: "\0").map(String.init)
    }
    static func extractVerificationScripts(of commit: String, from repository: String, to folder: URL) async throws(AutonomyVerificationFailure) {
        let optional = try await existingPaths(optionalScriptPaths, in: commit, repository: repository)
        try await extract(requiredScriptPaths + optional, of: commit, from: repository, to: folder)
    }
    /// The verification scripts of the base commit in a folder that no agent can write. Made anew each time.
    func materializeScripts(_ baseSHA: String, repository: String) async throws(AutonomyVerificationFailure) -> URL {
        guard let model else { throw .revoked }
        let root = model.autonomyWatchdog.watchdog.folder.appendingPathComponent("verify-scripts", isDirectory: true)
        let target = root.appendingPathComponent(baseSHA, isDirectory: true), partial = root.appendingPathComponent(".partial-" + UUID().uuidString, isDirectory: true)
        try Self.createFolder(root)
        // Folders of older bases have no use.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        try await Self.extractVerificationScripts(of: baseSHA, from: repository, to: partial)
        guard rename(partial.path, target.path) == 0 else { throw .files("rename") }
        return target
    }

    // MARK: - V1: tests

    /// The test targets or suites that cover a module. Any other module runs every test.
    private static let testsOfModule = ["AppCore": "AppCoreTests", "AppUI": "AppUITests", "AppTranscript": "AppUITests", "AgentContract": "AgentContractTests",
                                        "ClaudeAdapter": "ClaudeAdapterTests", "CodexAdapter": "CodexAdapterTests", "ACPAdapter": "ACPAdapterTests"]
    /// Names of the tests in the test files that the candidate changes; without such a file, the tests of the changed modules. Nil runs every test.
    static func testFilter(_ candidate: AutonomyCandidate, in repository: String) async throws(AutonomyVerificationFailure) -> String? {
        let changed = try await AutonomyGit.changedFiles(from: candidate.baseSHA, to: candidate.tree, in: repository)
        if !changed.contains(where: { $0.hasPrefix("Tests/") && $0.hasSuffix(".swift") }) {
            let modules = Set(changed.compactMap { path in
                let parts = path.split(separator: "/")
                return parts.count > 2 && parts[0] == "Sources" ? String(parts[1]) : nil
            })
            guard !modules.isEmpty else { throw .noTests }
            let tests = Set(modules.map { testsOfModule[$0] })
            let known = Set(String(decoding: try await AutonomyGit.run(["ls-tree", "-r", "--name-only", "-z", candidate.tree, "--", "Tests"], in: repository), as: UTF8.self)
                .split(separator: "\0").flatMap { $0.split(separator: "/").map { $0.hasSuffix(".swift") ? String($0.dropLast(6)) : String($0) } })
            // A filter without a match would run nothing.
            let names = tests.compactMap(\.self).filter(known.contains).sorted()
            guard names.count == tests.count else { return nil }
            return "(^|[./])(" + names.joined(separator: "|") + ")[./]"
        }
        let names = String(decoding: try await AutonomyGit.run(["diff", "--name-only", "--no-renames", "--no-ext-diff", "--diff-filter=AM", "-z", candidate.baseSHA, candidate.tree,
                                                               "--", "Tests"], in: repository), as: UTF8.self)
        var tests: Set<String> = []
        for path in names.split(separator: "\0") where path.hasSuffix(".swift") {
            let text = String(decoding: try await AutonomyGit.run(["show", candidate.tree + ":" + path], in: repository), as: UTF8.self)
            // The attribute and its function may stand on different lines.
            for match in text.matches(of: #/@Test\b(?:(?!@Test\b)[\s\S])*?\bfunc\s+(\w+)/#) { tests.insert(String(match.1)) }
            for match in text.matches(of: #/\bfunc\s+(test\w+)\s*\(/#) { tests.insert(String(match.1)) }
        }
        guard !tests.isEmpty else { throw .noTests }
        return "[./](" + tests.sorted().joined(separator: "|") + ")(\\(|$)"
    }

    /// Offline SwiftPM flags for isolated verification checkouts: pinned versions stay on local caches, macro plugins skip nested sandboxes.
    static func swiftTestArguments(filter: String?, cachePath: String? = nil, jobs: Int) -> [String] {
        var arguments = [
            "swift", "test",
            "--disable-sandbox",
            "--force-resolved-versions",
            "--disable-index-store",
            "-Xswiftc", "-Xfrontend", "-Xswiftc", "-disable-sandbox",
            "-j", String(jobs),
        ]
        if let cachePath { arguments += ["--cache-path", cachePath] }
        if let filter { arguments += ["--filter", filter] }
        return arguments
    }

    /// Seeds a SwiftPM cache inside `folder`, or uses the one of an earlier run there, from `repository/.build/repositories` when `defaultCache` does not yet hold every dependency.
    static func prepareOfflineSwiftPMCache(repository: String, in folder: URL, defaultCache: URL) async -> String? {
        let manager = FileManager.default
        let sourceRepos = URL(fileURLWithPath: repository).appendingPathComponent(".build/repositories", isDirectory: true)
        guard let entries = try? manager.contentsOfDirectory(atPath: sourceRepos.path).filter({ !$0.hasPrefix(".") }), !entries.isEmpty else { return nil }
        let sharedRepos = defaultCache.appendingPathComponent("repositories", isDirectory: true)
        if entries.allSatisfy({ manager.fileExists(atPath: sharedRepos.appendingPathComponent($0).path) }) { return nil }
        let cacheRoot = folder.appendingPathComponent(".swiftpm-cache", isDirectory: true)
        let targetRepos = cacheRoot.appendingPathComponent("repositories", isDirectory: true)
        if isKind(S_IFDIR, cacheRoot.path), isKind(S_IFDIR, targetRepos.path),
           entries.allSatisfy({ isKind(S_IFDIR, targetRepos.appendingPathComponent($0).path) }) { return cacheRoot.path }
        // `cp` would copy into a folder that exists, and through a link the host would write somewhere else.
        guard removeTree(cacheRoot.path) else { return nil }
        guard (try? manager.createDirectory(at: cacheRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        let copy = GitRunner(executable: "/bin/cp", timeout: 120, passesDirectoryFlag: false)
        if let result = try? await copy.run(["-cR", sourceRepos.path, targetRepos.path], in: cacheRoot.path), result.succeeded {
            return cacheRoot.path
        }
        guard (try? manager.copyItem(at: sourceRepos, to: targetRepos)) != nil else { return nil }
        return cacheRoot.path
    }

    func runTests(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        let session = session, repository = try currentProject().path
        let filter = try await Self.testFilter(candidate, in: repository)
        return try await withCheckout(of: candidate.tree, from: repository, session: session) { folder async throws(AutonomyVerificationFailure) in
            let cachePath = await Self.prepareOfflineSwiftPMCache(repository: repository, in: folder, defaultCache: swiftPMCache)
            guard let model else { throw .revoked }
            let jobs = model.hostResources.effectiveBuildJobs(weight: 1, hardware: model.hostResourceProvider.hardwareProfile())
            let workspace = Workspace(stage: .tests, path: folder.path, reads: [], workerID: Self.workerID())
            let result = try await run(workspace, "/usr/bin/xcrun", Self.swiftTestArguments(filter: filter, cachePath: cachePath, jobs: jobs), timeout: Self.testTimeout, session: session)
            guard result.status == 0 else { throw Self.failure(for: result) }
            guard result.provesTests ?? Self.provesTests(result.log) else { throw .noTests }
            return result.log
        }
    }

    // MARK: - V1: verify slots

    /// The exclusive use of one slot. The lock ends with `release`, with this object, or with the app.
    final class VerifySlotLease {
        private var descriptor: Int32
        private init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { release() }
        func release() {
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN)
            close(descriptor)
            descriptor = -1
        }
        /// Nil when somebody else has the lock, or when the file is not a plain file of this user.
        static func acquire(_ path: String) -> VerifySlotLease? {
            let file = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { return nil }
            var held = stat(), named = stat()
            // Another file may have taken the name meanwhile; its lock would be a different one.
            guard fstat(file, &held) == 0, held.st_mode & S_IFMT == S_IFREG, held.st_uid == getuid(), flock(file, LOCK_EX | LOCK_NB) == 0,
                  lstat(path, &named) == 0, named.st_dev == held.st_dev, named.st_ino == held.st_ino else { close(file); return nil }
            return VerifySlotLease(file)
        }
    }
    private struct VerifySlot { let lease: VerifySlotLease, folder: URL, state: URL }
    private struct TreeFile: Sendable { let mode: String, blob: String }

    /// What the host knows about a slot. It is kept in the data folder, which is closed to the tests.
    struct VerifySlotState: Codable, Equatable, Sendable {
        struct File: Codable, Equatable, Sendable {
            let blobSHA: String, mode: String
            let size: Int64, mtimeSec: Int, mtimeNsec: Int
            /// Code of a candidate can set the modification time back, but not these.
            let ctimeSec: Int, ctimeNsec: Int, inode: UInt64
            let linkTarget: String?

            /// The file as it is now; nil when it has another type than in the tree.
            init?(at path: String, blobSHA: String, mode: String) {
                var info = stat()
                let isLink = mode == "120000"
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == (isLink ? S_IFLNK : S_IFREG) else { return nil }
                self.blobSHA = blobSHA; self.mode = mode
                size = info.st_size; mtimeSec = info.st_mtimespec.tv_sec; mtimeNsec = info.st_mtimespec.tv_nsec
                ctimeSec = info.st_ctimespec.tv_sec; ctimeNsec = info.st_ctimespec.tv_nsec; inode = info.st_ino
                linkTarget = isLink ? try? FileManager.default.destinationOfSymbolicLink(atPath: path) : nil
            }
        }
        /// True from before a run until its end was clean; then nothing in the build folder counts.
        var dirty: Bool
        var files: [String: File]
    }

    private nonisolated static let slotBuildFolders = [".build", ".swiftpm-cache"], slotWebCache = ".vite-cache"

    /// A sibling of a replaced data folder and never inside it, because that folder is closed to the tests.
    static func defaultCacheRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        guard let path = environment["SWITCHBOARD_DATA_ROOT"], !path.isEmpty else {
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Switchboard", isDirectory: true)
        }
        let data = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        return data.deletingLastPathComponent().appendingPathComponent(data.lastPathComponent + "-caches", isDirectory: true)
    }
    static func verifyProjectHash(_ repository: String) -> String {
        String(CoordinatorSentMessageRecord.sha256(URL(fileURLWithPath: repository).resolvingSymlinksInPath().path).prefix(16))
    }

    /// Runs `body` on the files of `tree`, in a free slot or, without one, in a copy that is removed afterwards.
    private func withCheckout<Output>(of tree: String, from repository: String, session: UUID,
                                      _ body: (URL) async throws(AutonomyVerificationFailure) -> Output) async throws(AutonomyVerificationFailure) -> Output {
        guard let slot = try await acquireSlot(for: repository, session: session) else {
            AppLog.lifecycle.notice("No free verify slot; the check runs in a cold copy")
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-test-" + UUID().uuidString.lowercased(), isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try await Self.extract([], of: tree, from: repository, to: folder)
            return try await body(folder)
        }
        var mayStillRun = false
        defer { if mayStillRun { Self.abandonedLeases.append(slot.lease) } else { slot.lease.release() } }
        do {
            try await Self.sync(slot, to: tree, from: repository)
            let output = try await body(slot.folder)
            await Self.settle(slot, wipesBuild: false)
            return output
        } catch {
            mayStillRun = error == .processesAlive
            await Self.settle(slot, wipesBuild: true, staysDirty: mayStillRun)
            throw error
        }
    }

    /// Nil when every slot stays in use for `verifySlotWaitTimeout`.
    private func acquireSlot(for repository: String, session: UUID) async throws(AutonomyVerificationFailure) -> VerifySlot? {
        let hash = Self.verifyProjectHash(repository), project = verifySlotsRoot.appendingPathComponent(hash, isDirectory: true)
        let deadline = ContinuousClock.now + .seconds(verifySlotWaitTimeout)
        while true {
            guard session == self.session, !Task.isCancelled, let model else { throw .revoked }
            try Self.makeRealFolder(verifySlotsRoot)
            try Self.makeRealFolder(project)
            for index in 0..<max(1, model.hostResources.maxVerifySlots) {
                guard let lease = VerifySlotLease.acquire(project.appendingPathComponent("slot-\(index).lock").path) else { continue }
                return VerifySlot(lease: lease, folder: project.appendingPathComponent("slot-\(index)", isDirectory: true),
                                  state: model.autonomyWatchdog.dataFolder.appendingPathComponent("autonomy-verify-state/\(hash)/slot-\(index).state.json"))
            }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Makes the slot equal to `tree`. A file that is already right keeps its inode and time, so that the build stays warm.
    private static func sync(_ slot: VerifySlot, to tree: String, from repository: String) async throws(AutonomyVerificationFailure) {
        let wanted = try treeFiles(try await AutonomyGit.run(["ls-tree", "-r", "-z", tree], in: repository))
        let folder = slot.folder, stored = readState(slot.state), known = stored?.files ?? [:]
        // From here to the end of the run a crash of the app leaves a slot that is not trusted.
        try createFolder(slot.state.deletingLastPathComponent())
        try write(VerifySlotState(dirty: true, files: known), to: slot.state)
        let purge = await Task.detached { () -> Result<[String], AutonomyVerificationFailure> in
            do throws(AutonomyVerificationFailure) {
                try makeRealFolder(folder)
                guard cleanSlot(folder, wipesBuild: stored?.dirty != false) else { throw .files("verify slot") }
                return .success(try purgeSlot(folder, wanted: wanted, known: known))
            } catch { return .failure(error) }
        }.value
        let changed = try purge.get()
        if changed.count == wanted.count {
            try await extract([], of: tree, from: repository, to: folder)
        } else {
            // The system limits the length of an argument list.
            for start in stride(from: 0, to: changed.count, by: 500) {
                try await extract(Array(changed[start..<min(start + 500, changed.count)]), of: tree, from: repository, to: folder)
            }
        }
        var files = known.filter { wanted[$0.key] != nil }
        for path in changed {
            guard let file = wanted[path], let record = VerifySlotState.File(at: folder.path + "/" + path, blobSHA: file.blob, mode: file.mode) else { throw .files("archive") }
            files[path] = record
        }
        try write(VerifySlotState(dirty: true, files: files), to: slot.state)
    }

    /// Ends a run. The slot counts as clean only once everything that had to go is gone.
    private static func settle(_ slot: VerifySlot, wipesBuild: Bool, staysDirty: Bool = false) async {
        let folder = slot.folder
        let isClean = await Task.detached { cleanSlot(folder, wipesBuild: wipesBuild) }.value
        guard isClean, !staysDirty, var state = readState(slot.state) else {
            AppLog.lifecycle.error("Verify slot stays dirty: \(folder.lastPathComponent, privacy: .public)")
            return
        }
        state.dirty = false
        do { try write(state, to: slot.state) } catch { AppLog.lifecycle.error("Verify slot state not written: \(error.code, privacy: .public)") }
    }

    private static func readState(_ url: URL) -> VerifySlotState? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(VerifySlotState.self, from: $0) }
    }
    private static func write(_ state: VerifySlotState, to url: URL) throws(AutonomyVerificationFailure) {
        do { try JSONEncoder().encode(state).write(to: url, options: .atomic) } catch { throw .files(error.localizedDescription) }
    }

    private static func treeFiles(_ listing: Data) throws(AutonomyVerificationFailure) -> [String: TreeFile] {
        var files: [String: TreeFile] = [:]
        for entry in String(decoding: listing, as: UTF8.self).split(separator: "\0") {
            let parts = entry.split(separator: "\t", maxSplits: 1), fields = parts[0].split(separator: " ")
            guard parts.count == 2, fields.count == 3 else { throw .git("ls-tree") }
            // Through a link of the change in place of these folders the host would write somewhere else.
            let top = parts[1].prefix { $0 != "/" }.lowercased()
            guard top != slotWebCache, !slotBuildFolders.contains(top) else { throw .files("reserved name") }
            if fields[1] == "blob" { files[String(parts[1])] = TreeFile(mode: String(fields[0]), blob: String(fields[2])) }
        }
        return files
    }

    /// Removes the Web leftovers of a run and, when asked, everything that was built. True once nothing of it is left.
    private nonisolated static func cleanSlot(_ folder: URL, wipesBuild: Bool) -> Bool {
        let project = folder.deletingLastPathComponent()
        // Any sandbox may write to the cache folder; behind a link in its path these names would belong to something else.
        guard isKind(S_IFDIR, project.deletingLastPathComponent().path), isKind(S_IFDIR, project.path), isKind(S_IFDIR, folder.path) else { return false }
        var paths = [slotWebCache] + (wipesBuild ? slotBuildFolders : [])
        // A link in place of a build folder is never one of ours.
        paths += slotBuildFolders.filter { !wipesBuild && !isKind(S_IFDIR, folder.path + "/" + $0) }
        if isKind(S_IFDIR, folder.path + "/Web") { paths.append("Web/node_modules") }
        return paths.map { removeTree(folder.path + "/" + $0) }.allSatisfy(\.self)
    }

    /// Deletes what does not belong to the tree or is not exactly as the host left it. Returns the files to write.
    private nonisolated static func purgeSlot(_ folder: URL, wanted: [String: TreeFile], known: [String: VerifySlotState.File]) throws(AutonomyVerificationFailure) -> [String] {
        var folders: Set<String> = [], kept: Set<String> = [], pending = [""]
        for path in wanted.keys {
            var parent = (path as NSString).deletingLastPathComponent
            while !parent.isEmpty, folders.insert(parent).inserted { parent = (parent as NSString).deletingLastPathComponent }
        }
        while let parent = pending.popLast() {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path + "/" + parent) } catch { throw .files(error.localizedDescription) }
            for name in names where !(parent.isEmpty && slotBuildFolders.contains(name)) {
                let path = parent.isEmpty ? name : parent + "/" + name, full = folder.path + "/" + path
                if folders.contains(path), isKind(S_IFDIR, full) { unlock(full); pending.append(path); continue }
                if let file = wanted[path], let record = known[path], record == VerifySlotState.File(at: full, blobSHA: file.blob, mode: file.mode) { kept.insert(path); continue }
                guard removeTree(full) else { throw .files("verify slot") }
            }
        }
        return wanted.keys.filter { !kept.contains($0) }.sorted()
    }

    /// A folder of this name that is no link. Whatever else has the name goes; the target of a link stays untouched.
    private nonisolated static func makeRealFolder(_ url: URL) throws(AutonomyVerificationFailure) {
        if !isKind(S_IFDIR, url.path) {
            guard removeTree(url.path) else { throw .files("verify slot") }
            do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) } catch { throw .files(error.localizedDescription) }
        }
        unlock(url.path)
    }
    /// Code of a candidate may have closed its files to the next run.
    private nonisolated static func unlock(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        if info.st_flags != 0 { lchflags(path, 0) }
        if info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o700 != 0o700 { lchmod(path, 0o700) }
    }
    /// Removes a file, a link or a whole folder and follows no link. True when nothing is left.
    nonisolated static func removeTree(_ path: String) -> Bool {
        var info = stat()
        func isGone() -> Bool { lstat(path, &info) != 0 && errno == ENOENT }
        if isGone() { return true }
        try? FileManager.default.removeItem(atPath: path)
        if isGone() { return true }
        unlock(path)
        if isKind(S_IFDIR, path) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] { _ = removeTree(path + "/" + name) }
            rmdir(path)
        } else { unlink(path) }
        return isGone()
    }

    // MARK: - V1: the Web app

    nonisolated static func hasWebFiles(_ files: [String]) -> Bool { files.contains { $0.hasPrefix("Web/") } }
    /// Whether anything needs more than the Web checks. The change's own changelog fragment and the feature map need none.
    nonisolated static func hasNonWebCode(_ files: [String], changelogFragment: String?) -> Bool {
        files.contains { !$0.hasPrefix("Web/") && $0 != changelogFragment && $0 != "guides/FEATURE_MAP.md" }
    }
    /// Such a change reaches its users without a new build of this app.
    nonisolated static func isWebOnlyDiff(_ files: [String], changelogFragment: String?) -> Bool {
        hasWebFiles(files) && !hasNonWebCode(files, changelogFragment: changelogFragment)
    }
    /// Texts and media that neither the app, the Web app, the tests nor a script use. Any other path counts as code.
    nonisolated static func isNonCodeDiff(_ files: [String], changelogFragment: String?) -> Bool {
        !files.isEmpty && files.allSatisfy { file in
            // Rules for agents and access; one of them is also built into the app.
            let key = file.lowercased()
            guard !key.hasPrefix("guides/permissions/"), key != "permissions.md", key != "agents.md" else { return false }
            return file == changelogFragment || ["design/", "media/", "guides/", "docs/", "changelog.d/"].contains(where: file.hasPrefix) || !file.contains("/") && file.hasSuffix(".md")
        }
    }
    nonisolated static func editsWebDependencies(_ files: [String]) -> Bool { files.contains("Web/package.json") || files.contains(webLock) }
    private nonisolated static let webLock = "Web/package-lock.json"

    /// The folder of the installed dependencies, when they are exactly the ones that the change needs.
    static func verifyWebNodeModules(_ candidate: AutonomyCandidate, in repository: String) async throws(AutonomyVerificationFailure) -> String {
        guard !editsWebDependencies(try await AutonomyGit.changedFiles(from: candidate.baseSHA, to: candidate.tree, in: repository)) else { throw .nodeModulesMismatch }
        let modules = repository + "/Web/node_modules", record = modules + "/.package-lock.json", manager = FileManager.default
        guard isKind(S_IFDIR, repository + "/Web"), isKind(S_IFDIR, modules), isKind(S_IFREG, record), isKind(S_IFREG, repository + "/" + webLock),
              let lock = manager.contents(atPath: repository + "/" + webLock), let installed = manager.contents(atPath: record),
              let wanted = try? await AutonomyGit.run(["show", candidate.tree + ":" + webLock], in: repository), SHA256.hash(data: wanted) == SHA256.hash(data: lock),
              SHA256.hash(data: installed) == SHA256.hash(data: lock) || webLockMatches(lock, installed: installed) else { throw .nodeModulesMismatch }
        return modules
    }
    /// The type of the entry itself; a link is no folder.
    nonisolated static func isKind(_ kind: mode_t, _ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == kind
    }

    private struct WebLock: Decodable {
        struct Package: Decodable {
            let version: String?, resolved: String?, integrity: String?, optional: Bool?, os: Names?, cpu: Names?
            func isSame(as other: Package) -> Bool { version == other.version && resolved == other.resolved && integrity == other.integrity }
        }
        /// npm writes one name or a list of names.
        struct Names: Decodable {
            let values: [String]
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                values = try (try? container.decode(String.self)).map { [$0] } ?? container.decode([String].self)
            }
            /// `!name` excludes; otherwise one of the plain names must match, if there is any.
            func allow(_ name: String) -> Bool {
                let plain = values.filter { !$0.hasPrefix("!") }
                return !values.contains("!" + name) && (plain.isEmpty || plain.contains(name) || plain.contains("any"))
            }
        }
        let packages: [String: Package]
    }
    #if arch(arm64)
    nonisolated static let npmCPU = "arm64"
    #else
    nonisolated static let npmCPU = "x64"
    #endif
    /// The rule of `web_lockfile_matches_installed` in `scripts/verify-project.py`: only optional packages for another system may be missing.
    static func webLockMatches(_ lock: Data, installed: Data, os: String = "darwin", cpu: String = npmCPU) -> Bool {
        let decoder = JSONDecoder()
        guard let wanted = try? decoder.decode(WebLock.self, from: lock).packages.filter({ !$0.key.isEmpty }),
              let found = try? decoder.decode(WebLock.self, from: installed).packages.filter({ !$0.key.isEmpty }) else { return false }
        return found.allSatisfy { key, package in wanted[key]?.isSame(as: package) == true }
            && wanted.allSatisfy { key, package in
                found[key] != nil || package.optional == true && !(package.os?.allow(os) != false && package.cpu?.allow(cpu) != false)
            }
    }

    /// The changed test files relative to `Web`; empty when every test must run.
    static func webTestFilters(_ candidate: AutonomyCandidate, in repository: String) async throws(AutonomyVerificationFailure) -> [String] {
        let names = String(decoding: try await AutonomyGit.run(["diff", "--name-only", "--no-renames", "--no-ext-diff", "--no-relative", "--diff-filter=AM", "-z", candidate.baseSHA, candidate.tree,
                                                               "--", "Web/src"], in: repository), as: UTF8.self)
        let tests = names.split(separator: "\0").filter { $0.firstMatch(of: #/\.(?:test|spec)\.tsx?$/#) != nil }.map { String($0.dropFirst("Web/".count)) }
        // A name that the queue would refuse as a filter.
        return tests.allSatisfy { $0.wholeMatch(of: #/[A-Za-z0-9_.\/\-]+/#) != nil } ? tests : []
    }

    func runWebChecks(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        let session = session, project = try currentProject(), repository = project.path
        guard project.accessPresets?.contains("node") == true else { throw .notAllowed("node") }
        let modules = try await Self.verifyWebNodeModules(candidate, in: repository), filters = try await Self.webTestFilters(candidate, in: repository)
        return try await withCheckout(of: candidate.tree, from: repository, session: session) { folder async throws(AutonomyVerificationFailure) in
            let web = folder.appendingPathComponent("Web", isDirectory: true), cache = folder.appendingPathComponent(".vite-cache", isDirectory: true)
            // Through a link in its place the host would write somewhere else.
            guard Self.isKind(S_IFDIR, web.path) else { throw .files("Web") }
            let temporary = cache.appendingPathComponent("tmp", isDirectory: true)
            try Self.createFolder(temporary)
            do { try FileManager.default.createSymbolicLink(atPath: web.path + "/node_modules", withDestinationPath: modules) } catch { throw .files(error.localizedDescription) }
            var environment = ["TMPDIR": temporary.path, "VITE_CACHE_DIR": cache.appendingPathComponent("vite").path, "npm_config_cache": cache.appendingPathComponent("npm").path]
            @MainActor func npm(_ arguments: [String]) async throws(AutonomyVerificationFailure) -> Completion {
                let workspace = Workspace(stage: .tests, path: folder.path, reads: [modules], workerID: Self.workerID(), directory: web.path, extraEnvironment: environment)
                // The default loader writes the bundled configuration into node_modules, which is read-only here.
                let result = try await run(workspace, "/usr/bin/env", ["npm"] + arguments + ["--", "--configLoader", "runner"] + (arguments == ["test"] ? filters : []),
                                           timeout: Self.projectCheckTimeout, session: session)
                guard result.status == 0 else { throw Self.failure(for: result) }
                return result
            }
            let tests = try await npm(["test"])
            guard tests.provesTests ?? Self.provesTests(tests.log) else { throw .noTests }
            // The copy has no history to count the version from, and nobody uses this build.
            environment["SWITCHBOARD_APP_VERSION"] = "0.0.0"
            _ = try await npm(["run", "build"])
            return tests.log
        }
    }

    // MARK: - V1: the project's own command

    func runProjectCheck(_ check: AutonomyProjectCheck) async throws(AutonomyVerificationFailure) -> String {
        let session = session
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-check-" + UUID().uuidString.lowercased(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        if let prepare = check.prepareCommand {
            let source = try await preparedCopy(check, prepare, session: session)
            // Clones on APFS, so even large dependencies take no space.
            let copy = GitRunner(executable: "/bin/cp", timeout: 300, passesDirectoryFlag: false)
            guard let result = try? await copy.run(["-cR", source.path, folder.path], in: folder.deletingLastPathComponent().path), result.succeeded else { throw .files("copy") }
        } else {
            try await Self.extract([], of: check.baseSHA, from: check.repository, to: folder)
        }
        if let tree = check.tree {
            let patch = try await AutonomyGit.patch(from: check.baseSHA, to: tree, in: check.repository)
            _ = try await AutonomyGit.run(["apply", "--whitespace=nowarn", "-"], in: folder.path, input: patch,
                                          environment: ["GIT_CEILING_DIRECTORIES": folder.deletingLastPathComponent().path])
        }
        let result = try await runShell(check.command, in: folder, check, opensNetwork: false, session: session)
        guard result.status == 0 else { throw Self.failure(for: result) }
        return result.log
    }
    /// The base commit with its dependencies, made once. The user's command runs there with network, before any change of an agent exists in it.
    private func preparedCopy(_ check: AutonomyProjectCheck, _ command: String, session: UUID) async throws(AutonomyVerificationFailure) -> URL {
        let project = checkCache.appendingPathComponent(check.projectID.uuidString.lowercased(), isDirectory: true)
        let folder = project.appendingPathComponent(check.baseSHA, isDirectory: true), key = folder.path + "\0" + command
        func digest() async -> String? { try? await Task.detached(operation: { try AutonomyWatchdog.bundleSHA256(at: folder) }).value }
        if let known = preparedCopies[key], await digest() == known { return folder }
        preparedCopies = preparedCopies.filter { !$0.key.hasPrefix(project.path + "/") }
        // Copies of older commits have no use.
        try? FileManager.default.removeItem(at: project)
        try await Self.extract([], of: check.baseSHA, from: check.repository, to: folder)
        let result = try await runShell(command, in: folder, check, opensNetwork: true, session: session)
        guard result.status == 0 else { throw .commandFailed(status: result.status, log: result.log) }
        guard let hash = await digest() else { throw .files("prepared copy") }
        preparedCopies[key] = hash
        return folder
    }
    private func runShell(_ command: String, in folder: URL, _ check: AutonomyProjectCheck, opensNetwork: Bool, session: UUID) async throws(AutonomyVerificationFailure) -> Completion {
        let workspace = Workspace(stage: .tests, path: folder.path, reads: [], workerID: Self.workerID(), opensNetwork: opensNetwork, extraEnvironment: check.environment)
        return try await run(workspace, "/bin/sh", ["-c", "cd \"$1\" && exec /bin/sh -c \"$2\"", "sh", check.subfolder ?? ".", command], timeout: Self.projectCheckTimeout, session: session)
    }

    private static func workerID() -> String { "verify-" + UUID().uuidString.lowercased().prefix(8) }

    // MARK: - V2: build

    private struct Manifest: Encodable {
        struct Check: Encodable { let kind: String; let filters: [String] }
        let id: String, title: String, base: String, patch: String, checks: [Check], needs_live: Bool, restrictions: [String: Bool]
        var commit_message: String? = nil, train_eligible: Bool? = nil
    }
    /// A folder of the host with the files that a stage reads.
    private func withWorkFolder<Output>(_ body: (URL) async throws(AutonomyVerificationFailure) -> Output) async throws(AutonomyVerificationFailure) -> Output {
        guard let model else { throw .revoked }
        let folder = model.autonomyWatchdog.watchdog.folder.appendingPathComponent("verify-work-" + UUID().uuidString, isDirectory: true)
        try Self.createFolder(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await body(folder)
    }
    private static func queueArguments(_ scripts: URL, _ repository: String) -> [String] {
        ["python3", "-I", "-B", scripts.appendingPathComponent("scripts/verify-project.py").path, "--repo", repository, "--state-dir", repository + "/.build/verification"]
    }

    func build(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild {
        let repository = try currentProject().path
        guard let model else { throw .revoked }
        return try await stage(submit(candidate, needsLive: true), repository: repository, model: model)
    }
    /// The user decided about this branch, so the batch waits for no live check.
    func buildBranch(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String { try await submit(candidate, needsLive: false) }
    func buildWebOnly(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        let project = try currentProject()
        guard project.accessPresets?.contains("node") == true else { throw .notAllowed("node") }
        _ = try await Self.verifyWebNodeModules(candidate, in: project.path)
        let filters = try await Self.webTestFilters(candidate, in: project.path)
        return try await submit(candidate, needsLive: false, stage: .webBuild, checks: [.init(kind: "web-build", filters: []), .init(kind: "web-tests", filters: filters.isEmpty ? ["all"] : filters)],
                                restrictions: [:])
    }

    private func submit(_ candidate: AutonomyCandidate, needsLive: Bool, stage: Stage = .build, checks: [Manifest.Check] = [.init(kind: "build", filters: [])],
                        restrictions: [String: Bool] = ["allow_tests": false]) async throws(AutonomyVerificationFailure) -> String {
        let session = session, repository = try currentProject().path
        try await requireFreeQueue(candidate.baseSHA, repository: repository)
        let scripts = try await materializeScripts(candidate.baseSHA, repository: repository)
        let task = "autonomy-" + UUID().uuidString.lowercased().prefix(12)
        return try await withWorkFolder { folder async throws(AutonomyVerificationFailure) in
            let manifest = try await write(candidate, id: task, needsLive: needsLive, checks: checks, restrictions: restrictions, to: folder, repository: repository)
            let workspace = Workspace(stage: stage, path: repository, reads: [scripts.path, folder.path], workerID: Self.workerID())
            let queue = Self.queueArguments(scripts, repository)
            for arguments in [["submit", manifest.path], ["run"]] {
                let result = try await run(workspace, "/usr/bin/env", queue + arguments, timeout: Self.buildTimeout, session: session)
                guard result.status == 0 else { throw .commandFailed(status: result.status, log: result.log) }
            }
            guard let entry = VerificationQueueIO.readStatus(projectPath: repository).status?.tasks.first(where: { $0.id == task }),
                  entry.status == (needsLive ? "awaiting_live" : "verified"), let batch = entry.batch_id, Self.isPlainName(batch) else { throw .bundle("not_built") }
            return batch
        }
    }
    private func requireFreeQueue(_ baseSHA: String, repository: String) async throws(AutonomyVerificationFailure) {
        guard try await AutonomyGit.main(in: repository) == baseSHA else { throw .staleBase }
        // Any command of the queue applies the directives first, so the trains that the app gave up are gone before the look below.
        if model?.verificationObserver.snapshots[repository]?.cancelledOrphanTrainIDs.isEmpty == false {
            let session = session, scripts = try await materializeScripts(baseSHA, repository: repository)
            let workspace = Workspace(stage: .build, path: repository, reads: [scripts.path], workerID: Self.workerID())
            let result = try await run(workspace, "/usr/bin/env", Self.queueArguments(scripts, repository) + ["status"], timeout: 60, session: session)
            if result.status != 0 { AppLog.lifecycle.error("Orphaned trains not ended: status \(result.status, privacy: .public)") }
        }
        // The queue runs its oldest task first; another chat's tests must never run with these rights. A batch that awaits its live
        // check runs nothing; the slot tells whether somebody still works on it.
        let before = VerificationQueueIO.readStatus(projectPath: repository)
        let isUnused = !FileManager.default.fileExists(atPath: repository + "/.build/verification/status.json")
        guard isUnused || before.status != nil, before.status?.tasks.contains(where: { ["queued", "ready", "waiting", "waiting_dependencies", "planned", "running"].contains($0.status) }) != true,
              before.status?.release_slot.map({ $0.isExpired() }) != false else { throw .queueBusy }
    }
    private func write(_ candidate: AutonomyCandidate, id: String, needsLive: Bool, checks: [Manifest.Check] = [.init(kind: "build", filters: [])],
                       restrictions: [String: Bool] = ["allow_tests": false], ridesTrain: Bool = false, to folder: URL, repository: String) async throws(AutonomyVerificationFailure) -> URL {
        let patch = folder.appendingPathComponent(id + ".patch"), manifest = folder.appendingPathComponent(id + ".json")
        let bytes = try await AutonomyGit.patch(from: candidate.baseSHA, to: candidate.tree, in: repository)
        do {
            try bytes.write(to: patch)
            try JSONEncoder().encode(Manifest(id: id, title: candidate.title, base: candidate.baseSHA, patch: patch.path, checks: checks, needs_live: needsLive, restrictions: restrictions,
                                              commit_message: ridesTrain ? candidate.title : nil, train_eligible: ridesTrain ? true : nil)).write(to: manifest)
        } catch { throw .files(error.localizedDescription) }
        return manifest
    }

    // MARK: - V2: trains

    static func trainTask(_ trainID: String, _ runID: UUID) -> String { "autonomy-\(trainID.lowercased().prefix(8))-\(runID.uuidString.lowercased().prefix(12))" }

    func buildTrain(_ candidates: [AutonomyCandidate], trainID: String) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild {
        let session = session, repository = try currentProject().path
        guard let model, let base = candidates.first?.baseSHA, candidates.allSatisfy({ $0.baseSHA == base }) else { throw .revoked }
        try await requireFreeQueue(base, repository: repository)
        // An unfinished train of the chats would board these runs, and its tests must never run with these rights.
        guard VerificationQueueIO.readStatus(projectPath: repository).status?.active_train == nil else { throw .queueBusy }
        let scripts = try await materializeScripts(base, repository: repository)
        let runs = Dictionary(candidates.map { (Self.trainTask(trainID, $0.incidentID), $0.incidentID) }) { first, _ in first }
        do {
            let (batch, aboard) = try await withWorkFolder { folder async throws(AutonomyVerificationFailure) -> (String, Set<UUID>) in
                let workspace = Workspace(stage: .build, path: repository, reads: [scripts.path, folder.path], workerID: Self.workerID())
                let queue = Self.queueArguments(scripts, repository)
                for candidate in candidates {
                    let manifest = try await write(candidate, id: Self.trainTask(trainID, candidate.incidentID), needsLive: true, ridesTrain: true, to: folder, repository: repository)
                    let result = try await run(workspace, "/usr/bin/env", queue + ["submit", manifest.path], timeout: Self.publishTimeout, session: session)
                    guard result.status == 0 else { throw .commandFailed(status: result.status, log: result.log) }
                }
                let result = try await run(workspace, "/usr/bin/env", queue + ["train-run", "--no-debounce"], timeout: Self.buildTimeout, session: session)
                guard result.status != 2, result.status != 3 else { throw .queueBusy }
                guard result.status == 0 else { throw .commandFailed(status: result.status, log: result.log) }
                let tasks = VerificationQueueIO.readStatus(projectPath: repository).status?.tasks ?? []
                // Exit 0 also ends a train that found every task at fault.
                guard let batch = tasks.first(where: { runs[$0.id] != nil && $0.status == "awaiting_live" })?.batch_id, Self.isPlainName(batch) else {
                    throw .commandFailed(status: 1, log: result.log)
                }
                let members = tasks.filter { $0.batch_id == batch }
                // A chat submitted a task of its own meanwhile. Only its chat may answer for it.
                guard members.allSatisfy({ runs[$0.id] != nil }) else { throw .queueBusy }
                return (batch, Set(members.compactMap { runs[$0.id] }))
            }
            var staged = try await stage(batch, repository: repository, model: model)
            staged.runIDs = aboard
            return staged
        } catch {
            await discardTrain(trainID)
            throw error
        }
    }
    func discardTrain(_ trainID: String, state: String = "cancelled") async {
        do {
            let repository = try currentProject().path, prefix = "autonomy-\(trainID.lowercased().prefix(8))-"
            func tasks() -> [VerificationStatus.Entry] {
                (VerificationQueueIO.readStatus(projectPath: repository).status?.tasks ?? []).filter { $0.id.hasPrefix(prefix) && Self.isPlainName($0.id) }
            }
            guard !tasks().isEmpty else { return }
            let base = try await AutonomyGit.main(in: repository), session = session
            try await withWorkFolder { folder async throws(AutonomyVerificationFailure) in
                let scripts = folder.appendingPathComponent("source", isDirectory: true)
                try await Self.extractVerificationScripts(of: base, from: repository, to: scripts)
                let workspace = Workspace(stage: .build, path: repository, reads: [folder.path], workerID: Self.workerID()), queue = Self.queueArguments(scripts, repository)
                // Each step may find its work already done.
                for train in Set(tasks().compactMap(\.train_id)) where Self.isPlainName(train) && !train.hasPrefix("-") {
                    let marked = try await run(workspace, "/usr/bin/env", queue + ["mark-train-state", train, "--state", state], timeout: 60, session: session)
                    guard marked.status != 0 else { continue }
                    AppLog.lifecycle.error("Train \(train, privacy: .public) not marked \(state, privacy: .public): status \(marked.status, privacy: .public)")
                    // Only a batch with unfinished work: the refusal may mean that the train has already ended.
                    let open = tasks().filter { $0.train_id == train && ["planned", "running", "awaiting_live", "verified"].contains($0.status) }
                    for batch in Set(open.compactMap(\.batch_id)) where Self.isPlainName(batch) && !batch.hasPrefix("-") {
                        let cancelled = try await run(workspace, "/usr/bin/env", queue + ["cancel", batch], timeout: 60, session: session)
                        if cancelled.status != 0 { AppLog.lifecycle.error("Batch \(batch, privacy: .public) not cancelled: status \(cancelled.status, privacy: .public)") }
                    }
                }
                for task in tasks() where ["queued", "planned", "batch_conflict", "base_broken"].contains(task.status) {
                    _ = try await run(workspace, "/usr/bin/env", queue + ["cancel", task.id], timeout: 60, session: session)
                }
            }
        } catch { AppLog.lifecycle.error("Train not discarded: \(error.code, privacy: .public)") }
    }
    private static func isPlainName(_ name: String) -> Bool { !name.isEmpty && !name.hasPrefix(".") && name.utf8.allSatisfy { $0 != 0 && $0 != UInt8(ascii: "/") } }

    /// Copies the built bundle out of the repository, then checks the copy, which no agent can reach.
    private func stage(_ batchID: String, repository: String, model: WorkspaceModel) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild {
        let runtime = model.autonomyWatchdog, nonce = UUID().uuidString
        let built = URL(fileURLWithPath: repository).appendingPathComponent(".build/verification/batches/\(batchID)/artifact/\(AppIdentity.bundleName)", isDirectory: true)
        let staged = runtime.watchdog.pendingBundle(nonce), folder = staged.deletingLastPathComponent()
        guard built.resolvingSymlinksInPath().path == URL(fileURLWithPath: repository).resolvingSymlinksInPath().path + "/.build/verification/batches/\(batchID)/artifact/\(AppIdentity.bundleName)" else {
            throw .bundle("path")
        }
        try Self.createFolder(folder.deletingLastPathComponent())
        try Self.createFolder(folder)
        do {
            try await Task.detached { try FileManager.default.copyItem(at: built, to: staged) }.value
            let signature = try await runtime.readSignature(staged), running = try await runtime.readSignature(model.hostBundle.bundle)
            guard signature.teamID == running.teamID else { throw AutonomyVerificationFailure.bundle("team") }
            let hash = try await Task.detached { try AutonomyWatchdog.bundleSHA256(at: staged) }.value
            return AutonomyStagedBuild(bootNonce: nonce, batchID: batchID, bundleSHA256: hash)
        } catch {
            runtime.watchdog.discard(nonce)
            throw error as? AutonomyVerificationFailure ?? .bundle("signature")
        }
    }

    // MARK: - V3: publish

    private struct Evidence: Encodable {
        let snapshot_digest: String, executable_sha256: String, running_executable: String, pid: Int32, verified_by: String, checks: [String]
    }
    /// The fields of two files of the queue, each of which has one of them.
    private struct BatchIdentity: Decodable { let digest: String?, executable_sha256: String? }
    private struct Attempt: Decodable {
        struct Plan: Decodable { let head: String }
        let state: String, plan: Plan
    }
    private static func batchFolder(_ batchID: String, _ repository: String) -> URL {
        URL(fileURLWithPath: repository).appendingPathComponent(".build/verification/batches/\(batchID)", isDirectory: true)
    }
    /// The commit that a publication of this batch pushed or tried to push; nil before the first try.
    static func attemptedCommit(_ batchID: String, repository: String) -> (commit: String, confirmed: Bool)? {
        guard isPlainName(batchID), let data = try? Data(contentsOf: batchFolder(batchID, repository).appendingPathComponent("publication-attempt.json")),
              let attempt = try? JSONDecoder().decode(Attempt.self, from: data) else { return nil }
        return (attempt.plan.head, attempt.state == "published")
    }
    /// Lets the user publish again after the remote showed that the earlier push did not arrive. The old record is kept.
    static func setAsideAttempt(_ batchID: String, repository: String) {
        guard isPlainName(batchID) else { return }
        let file = batchFolder(batchID, repository).appendingPathComponent("publication-attempt.json")
        try? FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("publication-attempt-\(UUID().uuidString).json"))
    }

    func publish(_ candidate: AutonomyCandidate, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String {
        try await publish(message: candidate.title, base: candidate.baseSHA, batchID: batchID, bundleSHA256: bundleSHA256, gitIntegrity: gitIntegrity)
    }
    func publishTrain(_ candidates: [AutonomyCandidate], trainID: String, batchID: String, bundleSHA256: String,
                      gitIntegrity: String) async throws(AutonomyVerificationFailure) -> [UUID: String] {
        guard let base = candidates.first?.baseSHA, candidates.allSatisfy({ $0.baseSHA == base }) else { throw .staleBase }
        let repository = try currentProject().path
        // The queue knows the message of each task.
        let head = try await publish(message: nil, base: base, batchID: batchID, bundleSHA256: bundleSHA256, gitIntegrity: gitIntegrity)
        let tasks = VerificationQueueIO.readStatus(projectPath: repository).status?.tasks ?? []
        return Dictionary(candidates.map { candidate in
            (candidate.incidentID, tasks.first { $0.id == Self.trainTask(trainID, candidate.incidentID) }?.commit ?? head)
        }) { first, _ in first }
    }
    /// Without a message the queue uses the ones of the tasks.
    private func publish(message: String?, base: String, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String {
        let session = session, repository = try currentProject().path
        guard let model else { throw .revoked }
        guard Self.isPlainName(batchID) else { throw .bundle("batch") }
        guard try await AutonomyGit.main(in: repository) == base else { throw .staleBase }
        let running = model.hostBundle.bundle
        guard let hash = try? await Task.detached(operation: { try AutonomyWatchdog.bundleSHA256(at: running) }).value, hash == bundleSHA256 else { throw .bundle("not_running") }
        guard try AutonomyGit.integrity(of: repository) == gitIntegrity else { throw .tampered }
        let scripts = try await materializeScripts(base, repository: repository), batch = Self.batchFolder(batchID, repository)
        func text(_ file: String, _ key: KeyPath<BatchIdentity, String?>) throws(AutonomyVerificationFailure) -> String {
            guard let data = try? Data(contentsOf: batch.appendingPathComponent(file)),
                  let value = (try? JSONDecoder().decode(BatchIdentity.self, from: data))?[keyPath: key] else { throw .bundle("identity") }
            return value
        }
        let evidence = Evidence(snapshot_digest: try text("snapshot/manifest.json", \.digest), executable_sha256: try text("artifact/identity.json", \.executable_sha256),
                                running_executable: running.appendingPathComponent("Contents/MacOS/\(AppIdentity.executableName)").path,
                                pid: getpid(), verified_by: "autonomy", checks: ["Started under the watchdog", "No serious incident during the observation time"])
        return try await withWorkFolder { folder async throws(AutonomyVerificationFailure) in
            let file = folder.appendingPathComponent("evidence.json")
            do { try JSONEncoder().encode(evidence).write(to: file) } catch { throw .files(error.localizedDescription) }
            let workspace = Workspace(stage: .publish, path: repository, reads: [scripts.path, folder.path], workerID: Self.workerID())
            let queue = Self.queueArguments(scripts, repository)
            // A second try after a failed push finds the batch already confirmed.
            if VerificationQueueIO.readStatus(projectPath: repository).status?.tasks.first(where: { $0.batch_id == batchID })?.status == "awaiting_live" {
                let confirmed = try await run(workspace, "/usr/bin/env", queue + ["confirm-live", batchID, file.path], timeout: Self.publishTimeout, session: session)
                guard confirmed.status != 3 else { throw .slotDisplaced }
                guard confirmed.status == 0 else { throw .commandFailed(status: confirmed.status, log: confirmed.log) }
            }
            return try await push(message: message, base: base, batchID: batchID, gitIntegrity: gitIntegrity, workspace: workspace, queue: queue, session: session)
        }
    }
    private func push(message: String?, base: String, batchID: String, gitIntegrity: String, workspace: Workspace, queue: [String],
                      session: UUID) async throws(AutonomyVerificationFailure) -> String {
        let repository = workspace.path
        // The step before may have taken a while.
        guard try AutonomyGit.integrity(of: repository) == gitIntegrity else { throw .tampered }
        guard session == self.session, !Task.isCancelled else { throw .revoked }
        isPushing = true; stoppedWhilePushing = false
        defer { isPushing = false }
        do {
            let pushed = try await run(workspace, "/usr/bin/env", queue + ["publish", batchID] + (message.map { ["--message", $0] } ?? []) + ["--expected-remote-base", base],
                                       timeout: Self.publishTimeout, session: session, interruptible: false)
            let attempt = Self.attemptedCommit(batchID, repository: repository)
            guard !stoppedWhilePushing else { throw AutonomyVerificationFailure.uncertain("stopped") }
            if pushed.status == 0, let attempt, attempt.confirmed { return attempt.commit }
            // Without a record the script refused before it pushed.
            throw attempt == nil ? pushed.status == 3 ? AutonomyVerificationFailure.slotDisplaced : .commandFailed(status: pushed.status, log: pushed.log) : .uncertain("unconfirmed")
        } catch {
            let failure = error as? AutonomyVerificationFailure ?? .uncertain("unknown")
            switch failure {
            case .revoked, .timedOut, .processesAlive: throw .uncertain(failure.code)
            default: throw failure
            }
        }
    }

    // MARK: - Release slot

    /// One step with the release slot. The sandbox is the one of the build, which has neither GitHub nor code of the candidate; the scripts
    /// have a folder of their own, because the observation runs beside other stages.
    func slot(_ step: AutonomySlotStep, batchID: String, baseSHA: String) async -> AutonomySlotResult {
        let session = session
        do {
            let repository = try currentProject().path
            guard Self.isPlainName(batchID), !batchID.hasPrefix("-") else { return .failed }
            return try await withWorkFolder { folder async throws(AutonomyVerificationFailure) in
                let scripts = folder.appendingPathComponent("source", isDirectory: true)
                try await Self.extractVerificationScripts(of: baseSHA, from: repository, to: scripts)
                let workspace = Workspace(stage: .build, path: repository, reads: [folder.path], workerID: Self.workerID())
                let result = try await run(workspace, "/usr/bin/env", Self.queueArguments(scripts, repository) + step.arguments(batchID), timeout: 60, session: session)
                return AutonomySlotResult(status: result.status, log: result.log)
            }
        } catch {
            AppLog.lifecycle.error("Release slot step failed: \(error.code, privacy: .public)")
            return .failed
        }
    }

    // MARK: - Branches that the user publishes

    func publishBranch(_ candidate: AutonomyCandidate, batchID: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String {
        let session = session, repository = try currentProject().path
        guard Self.isPlainName(batchID) else { throw .bundle("batch") }
        guard try await AutonomyGit.main(in: repository) == candidate.baseSHA else { throw .staleBase }
        let scripts = try await materializeScripts(candidate.baseSHA, repository: repository)
        let workspace = Workspace(stage: .publish, path: repository, reads: [scripts.path], workerID: Self.workerID())
        return try await push(message: candidate.title, base: candidate.baseSHA, batchID: batchID, gitIntegrity: gitIntegrity, workspace: workspace, queue: Self.queueArguments(scripts, repository), session: session)
    }
    /// Never forced: the remote refuses a branch that went on without this commit.
    func pushCommit(_ commit: String, to branch: String, repository: String) async throws(AutonomyVerificationFailure) {
        guard !isPushing else { throw .queueBusy }
        let workspace = Workspace(stage: .publish, path: repository, reads: [], workerID: Self.workerID())
        isPushing = true; stoppedWhilePushing = false
        defer { isPushing = false }
        let result = try await run(workspace, "/usr/bin/env", ["git", "push", "--no-verify", "origin", commit + ":refs/heads/" + branch], timeout: Self.publishTimeout,
                                   session: session, interruptible: false)
        guard result.status == 0 else { throw .commandFailed(status: result.status, log: result.log) }
    }
}
