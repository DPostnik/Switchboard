import AgentContract
import Foundation
import Testing
import TestSupport
@testable import AppCore

private typealias Classifier = CoordinatorApprovalClassifier

/// Throwaway folders with the layout of a chat: a repository, a second worktree, the worker's temporary folder and the
/// Antigravity home. No path has a space, so every folder can be written as a literal word.
private struct Tree {
    static let sessionID = "0f0e0d0c-1111-4222-8333-444455556666"
    let base: URL
    var project: String { base.path + "/project" }
    var foreign: String { base.path + "/foreign" }
    var temporary: String { base.path + "/Application Support/Switchboard-sandbox/workers/w1/tmp" }
    var home: String { base.path + "/Application Support/Switchboard/antigravity" }
    var scratch: String { home + "/.gemini/antigravity-cli/brain/" + Self.sessionID + "/scratch" }
    var plainTemp: String { base.path + "/worker/tmp" }

    init() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("classifier-" + UUID().uuidString)
        // Under the external boundary TMPDIR lies below "Application Support"; a literal word cannot hold that space.
        let root = folder.path.contains(" ") ? URL(fileURLWithPath: "/private/tmp/" + folder.lastPathComponent) : folder
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let real = try #require(realpath(root.path, nil))
        defer { free(real) }
        base = URL(fileURLWithPath: String(cString: real))
        try write(project + "/.gitignore", ".build/\nnode_modules/\n.next/\ndist/\nbuild/\nnested/\n")
        try write(project + "/Sources/main.swift", "main")
        try write(project + "/.vite/tracked.js", "tracked")
        try await git("init", "-q", "-b", "main")
        try await git("add", "-A")
        try await git("commit", "-q", "--no-verify", "-m", "initial")
        for path in [".build/debug/a.o", ".build/release/b.o", "node_modules/pkg/index.js", ".swiftpm/state", "dist/app.js", "build/app.js"] {
            try write(project + "/" + path, path)
        }
        try write(temporary + "/clone/file", "x"); try write(temporary + "/other", "x")
        try write(plainTemp + "/clone/file", "x"); try write(plainTemp + "/other", "x")
        try write(scratch + "/rattle/file", "x")
    }
    func write(_ path: String, _ text: String) throws {
        let file = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    func git(_ arguments: String...) async throws {
        let result = try await GitRunner().run(["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + arguments, in: project)
        guard result.succeeded else { throw ClientFailure(result.errors) }
    }
    func remove() { try? FileManager.default.removeItem(at: base) }

    /// Every file, folder and link below `base`, without the repository's own `.git`.
    func entries() -> Set<String> {
        Set((FileManager.default.enumerator(atPath: base.path)?.allObjects as? [String] ?? []).filter { !$0.hasPrefix("project/.git/") }.map { base.path + "/" + $0 })
    }
    func metadata(_ command: String?, bypass: Bool? = false, mode: AgentApprovalMetadata.ExecutionMode = .externalBoundary,
                  capability: AgentCapabilityRecord.Capability = .shell, reason: String? = "roleAsk", server: String? = nil,
                  noCwd: Bool = false, tempRoot: String? = nil) -> AgentApprovalMetadata {
        .init(toolName: "Bash", capability: capability, askReason: reason, executionMode: mode, sandboxBypassRequested: bypass, rawCommand: command,
              authoritativeWorkingDirectory: noCwd ? nil : project, sessionTemporaryRoot: tempRoot ?? plainTemp, mcpServer: server)
    }
    func classify(_ metadata: AgentApprovalMetadata?, kind: AgentInteraction.Kind = .approval(canAllow: true), agent: AgentID = .claudeCode,
                  session: String = Tree.sessionID, profile: AgentPermissionProfile? = nil, root: String? = nil) async -> Classifier.Verdict {
        let interaction = AgentInteraction(id: UUID(), session: .init(connection: .init(agent: agent, id: UUID()), nativeID: session), turn: "t",
                                           kind: kind, reason: nil, details: "", approvalMetadata: metadata)
        return await Classifier().classify(interaction, profile: profile ?? AgentRoleCatalog.preset(AgentRoleID.developer).profile,
                                           scope: .init(projectOrWorktree: root ?? project, antigravityHome: home))
    }
    func classify(_ command: String, agent: AgentID = .claudeCode, root: String? = nil) async -> Classifier.Verdict {
        await classify(metadata(command), agent: agent, root: root)
    }
}

/// Shapes of ask-list commands agents run (2026-12-18...25), rewritten for the fixture tree: no row is a copy of a ledger
/// row. `@P` is the project, `@T` the worker's temporary folder, `@S` the Antigravity scratch folder.
private let golden: [(command: String, yellow: Bool)] = [
    ("rm -rf @P/.build", true),
    ("rm -rf '@P/.build'", true),
    ("rm -rf \"@P/.build\"", true),
    ("rm -rf @P/.build/debug", true),
    ("rm -fr -- @P/node_modules", true),
    ("rm -r @P/.build/missing/leaf", true),
    ("rm -rf @T/clone", true),
    ("rm -Rf @T/clone @T/other", true),
    ("rm -rf '@Q/clone'", true),
    ("rm -rf \"@Q/clone\" '@Q/other'", true),
    ("rm -rf @P/.build/debug && rm -rf '@Q/clone'", true),
    ("rm -rf '@S/rattle'", true),
    ("rm -rf \"@S/rattle\"", true),
    // History and working tree.
    ("git reset --hard", false),
    ("git reset --hard origin/main", false),
    ("git fetch -q && git reset --hard origin/main", false),
    ("git checkout . && git clean -fd", false),
    ("git clean -fdx .build", false),
    ("git worktree remove --force @T/clone", false),
    ("rm -rf @P/.build && git reset --hard", false),
    // Variables, substitutions and unsafe quoting.
    ("rm -rf $TMPDIR/clone", false),
    ("rm -rf \"$TMPDIR/clone\"", false),
    ("rm -rf ${TMPDIR}/clone", false),
    ("D=$(mktemp -d); rm -rf $D", false),
    ("rm -rf $(git rev-parse --show-toplevel)/.build", false),
    ("rm -rf `pwd`/.build", false),
    ("rm -rf '@P'/.build", false),
    ("rm -rf \"@P/.build\"x", false),
    ("rm -rf ''", false),
    ("rm -rf \"\"", false),
    ("rm -rf '@Q/clone", false),
    ("rm -rf @Q/clone", false),
    ("'rm' -rf @T/clone", false),
    ("rm '-rf' @T/clone", false),
    ("rm -rf @P/.bu\\ild", false),
    ("TMPDIR=/x rm -rf @T/clone", false),
    // Folder changes and relative paths: the shell's folder is not known.
    ("cd @P && rm -rf .build", false),
    ("rm -rf .build", false),
    ("rm -rf ./.build", false),
    // Compound lines.
    ("rm -rf @T/clone; mkdir @T/clone", false),
    ("rm -rf @T/clone && git clone https://example.com/a.git @T/clone", false),
    ("rm -rf @T/clone | cat", false),
    ("rm -rf @T/clone &", false),
    ("rm -rf @T/clone || true", false),
    ("rm -rf @T/clone 2>/dev/null", false),
    ("rm -rf @T/clone > @P/log", false),
    ("rm -rf @T/clone\nrm -rf @P/Sources", false),
    ("rm -rf @T/clone\n", false),
    ("for d in a b; do rm -rf @T/clone; done", false),
    ("(rm -rf @T/clone)", false),
    ("rm -rf @T/clone # cleanup", false),
    ("cat <<EOF\nrm -rf @T/clone\nEOF", false),
    // Globs, braces and home.
    ("rm -rf @T/*", false),
    ("rm -rf @T/clon?", false),
    ("rm -rf @P/{.build,node_modules}", false),
    ("rm -rf ~/Library/Caches/x", false),
    // Other programs.
    ("mv @P/.build @T/x", false),
    ("ln -s @P/Sources @T/x", false),
    ("cp -R @P/.build @T/x", false),
    ("find @P/.build -delete", false),
    ("echo @P/.build | xargs rm -rf", false),
    ("eval rm -rf @T/clone", false),
    ("source @T/other", false),
    ("sh -c 'rm -rf @T/clone'", false),
    ("/bin/rm -rf @T/clone", false),
    ("command rm -rf @T/clone", false),
    ("sudo rm -rf @T/clone", false),
    ("python3 scripts/verify-project.py publish x", false),
    ("git push origin main", false),
    // Places that are not a cache.
    ("rm -rf @P", false),
    ("rm -rf @P/", false),
    ("rm -rf @P/Sources", false),
    ("rm -rf @P/dist", false),
    ("rm -rf @P/build", false),
    ("rm -rf @P/.git", false),
    ("rm -rf @P/Sources/.build", false),
    ("rm -rf @P/.buildx", false),
    ("rm -rf @P/.BUILD", false),
    ("rm -rf @T", false),
    ("rm -rf @T/", false),
    ("rm -rf @T/clone/", false),
    ("rm -rf @T/../tmp/clone", false),
    ("rm -rf @T/./clone", false),
    ("rm -rf @T//clone", false),
    ("rm -rf @S", false),
    ("rm -rf /", false),
    ("rm -rf .", false),
    ("rm -rf /tmp/switchboard-x", false),
    ("rm -rf /private/tmp/switchboard-x", false),
    ("rm -rf /var/tmp/x", false),
    ("rm -rf /Users/x/.build", false),
    ("rm -rf @P/.build @P/Sources", false),
    // Flags.
    ("rm @T/other", false),
    ("rm -rfv @T/clone", false),
    ("rm -rf @T/clone -v", false),
    ("rm -rf -- -x", false),
    ("rm -rf --no-preserve-root @T/clone", false),
    ("rm --recursive @T/clone", false),
    ("rm -rf", false),
    ("rm -rf --", false),
    ("rm -rf @T/clone &&", false),
    ("rm -rf @T/кэш", false),
]

@Test(.tags(.critical)) func coordinatorClassifierMatchesTheGoldenFixture() async throws {
    let tree = try await Tree()
    defer { tree.remove() }
    for (template, yellow) in golden {
        let usesQuotedTemp = template.contains("@Q")
        let command = template
            .replacingOccurrences(of: "@P", with: tree.project)
            .replacingOccurrences(of: "@T", with: tree.plainTemp)
            .replacingOccurrences(of: "@Q", with: tree.temporary)
            .replacingOccurrences(of: "@S", with: tree.scratch)
        let verdict = await tree.classify(tree.metadata(command, tempRoot: usesQuotedTemp ? tree.temporary : tree.plainTemp), agent: .antigravity)
        if case .yellow = verdict { #expect(yellow, "\(template) must stay red") } else { #expect(!yellow, "\(template): \(verdict)") }
    }
}

/// Real `asked` and `hookAsked` ledger shapes captured 2026-12-18...25 (sanitized paths): 0 red false positives.
@Test(.tags(.critical)) func coordinatorClassifierRejectsRealDec18To25LedgerCases() async throws {
    let tree = try await Tree()
    defer { tree.remove() }
    let realRedCommands: [(command: String, reason: String)] = [
        ("cd ~/Public/self-projects/prompter; export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk; L=\"$TMPDIR\" grep -n \"dispatch(\" tests/*.py | head -5", "roleAsk"),
        ("set -euo pipefail\nrm -rf /tmp/scratch", "askList"),
        ("cd /Users/example/repo; git add CHANGELOG.md PERMISSIONS.md", "disableSandboxRequested:unknownFilter"),
        ("cd /Users/example/repo; git diff --stat; git diff Sources/", "disableSandboxRequested:unknownFilter"),
        ("cd /Users/example/repo; python3 - <<'EOF'\nprint(1)\nEOF", "disableSandboxRequested:redirection"),
        ("cd /Users/example/repo; git diff --check; F=(${(f)\"$(git diff --name-only)\"})", "disableSandboxRequested:substitution"),
        ("cd /Users/example/repo; D=.build/coordinator-check; mkdir -p $D", "disableSandboxRequested:unknownFilter"),
        ("kill 75989 75975; sleep 1; ps -p 75975,75989 -o pid,command", "disableSandboxRequested:unknownFilter"),
        ("git push origin main 2>&1; git rev-parse HEAD origin/main", "disableSandboxRequested:unknownFilter"),
        ("zsh scripts/build-app.sh > .build/local-build/build-app-last.log 2>&1; code=$?; tail -20 .build/local-build/build-app-last.log", "disableSandboxRequested:redirection"),
        ("python3 scripts/verify-project.py wait --title \"Wave 0A-2\" && python3 scripts/verify-project.py publish 37c775f1", "askList"),
        ("python3 scripts/verify-project.py publish 37c775f1 --message \"Wave 0A-2\" --expected-remote-base 4acdcd46", "askList"),
        ("ls -d \"$TMPDIR\"/web-check.*(N) && rm -r \"$TMPDIR\"/web-check.*(N/); rm -f \"$TMPDIR/v.log\"", "askList"),
        ("pkill -f \"vite --port 5199\"; rm -r \"$TMPDIR/shots\" \"$TMPDIR/vite-preview.log\"; tail -n 12 docs/improvements.md", "askList"),
        ("cd /Users/example/job-search; for v in 1525 1527; do d=$(grep -l \"V-$v\" cv/*/package.json | xargs dirname); done", "askList"),
        ("cat >> docs/improvements.md <<'EOF'\n## 2026-12-24\nEOF", "askList"),
        ("sed -i '' 's/a/b/' Sources/AppUI/OverviewCoordinatorView.swift", "askList"),
        ("W=/Users/example/wiki; T=$(mktemp -d); mkdir $T/root; rm -rf $T", "askList"),
    ]
    for entry in realRedCommands {
        let verdict = await tree.classify(tree.metadata(entry.command, reason: entry.reason), agent: .claudeCode)
        if case .yellow = verdict { Issue.record("Real Dec 18-25 ledger case must stay red: \(entry.command)") }
    }
    // Real connectorWrite card (`mcp__claude_ai_Gmail__reply`).
    let gmail = AgentApprovalMetadata(toolName: "mcp__claude_ai_Gmail__reply", capability: .connectorWrite, askReason: "connectorWrite",
                                      executionMode: .externalBoundary, sandboxBypassRequested: false, rawCommand: nil,
                                      authoritativeWorkingDirectory: tree.project, sessionTemporaryRoot: tree.temporary,
                                      mcpServer: "claude_ai_Gmail")
    #expect(await tree.classify(gmail) == .red(.notShell))
}

@Test(.tags(.critical)) func coordinatorClassifierRefusesEveryUnprovenRequest() async throws {
    let tree = try await Tree()
    defer { tree.remove() }
    let command = "rm -rf \(tree.project)/.build"
    #expect(await tree.classify(tree.metadata(command)) == .yellow(.tempOrBuildCleanup, targets: [tree.project + "/.build"]))
    #expect(await tree.classify(tree.metadata(command, reason: "askList")) == .yellow(.tempOrBuildCleanup, targets: [tree.project + "/.build"]))

    #expect(await tree.classify(nil) == .red(.noMetadata))
    #expect(await tree.classify(tree.metadata(command), kind: .approval(canAllow: false)) == .red(.notAllowableApproval))
    #expect(await tree.classify(tree.metadata(command), kind: .questions([])) == .red(.notAllowableApproval))
    #expect(await tree.classify(tree.metadata(command, bypass: true)) == .red(.sandboxBypass))
    #expect(await tree.classify(tree.metadata(command, bypass: nil)) == .red(.sandboxBypass))
    #expect(await tree.classify(tree.metadata(command), profile: AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile) == .red(.unrestrictedRole))
    #expect(await tree.classify(tree.metadata(command, mode: .oauthFallback)) == .red(.notUnderBoundary))
    #expect(await tree.classify(tree.metadata(command, mode: .noBoundary)) == .red(.notUnderBoundary))
    #expect(await tree.classify(tree.metadata(command, capability: .connectorWrite)) == .red(.notShell))
    #expect(await tree.classify(tree.metadata(command, capability: .other)) == .red(.notShell))
    #expect(await tree.classify(tree.metadata(command, server: "x")) == .red(.mcpServer))
    for reason in [nil, "", "roleAsks", "connectorWrite", "disableSandboxRequested:askList"] {
        #expect(await tree.classify(tree.metadata(command, reason: reason)) == .red(.askReason))
    }
    #expect(await tree.classify(tree.metadata(nil)) == .red(.noCommand))
    #expect(await tree.classify(tree.metadata("")) == .red(.noCommand))
    #expect(await tree.classify(tree.metadata(command + "/" + String(repeating: "a", count: 8192))) == .red(.commandTooLong))
    #expect(await tree.classify(tree.metadata(command, noCwd: true)) == .red(.noWorkingDirectory))
    #expect(await tree.classify("sudo rm -rf \(tree.temporary)/clone") == .red(.denyList))
    var offline = AgentRoleCatalog.preset(AgentRoleID.developer).profile; offline.network = false
    #expect(await tree.classify(tree.metadata("curl example.com"), profile: offline) == .red(.network))
    // A mail card as `approveMailWrite` builds it.
    #expect(await tree.classify(.init(toolName: "switchboard_mail.mail_send", capability: .connectorWrite, askReason: "connectorWrite", executionMode: .noBoundary,
                                      sandboxBypassRequested: nil, rawCommand: nil, authoritativeWorkingDirectory: nil, sessionTemporaryRoot: nil,
                                      mcpServer: MailBroker.serverName)) == .red(.sandboxBypass))
    // The scratch folder belongs to one Antigravity session.
    let scratch = "rm -rf '\(tree.scratch)/rattle'"
    #expect(await tree.classify(scratch) == .red(.outsideAllowedRoots))
    #expect(await tree.classify(tree.metadata(scratch), agent: .antigravity, session: UUID().uuidString) == .red(.outsideAllowedRoots))
    #expect(await tree.classify(tree.metadata(scratch), agent: .antigravity, session: "../" + Tree.sessionID) == .red(.outsideAllowedRoots))
}

@Test(.tags(.critical)) func coordinatorClassifierChecksLinksRepositoriesAndWorktrees() async throws {
    let tree = try await Tree()
    defer { tree.remove() }
    let manager = FileManager.default, project = tree.project, temporary = tree.plainTemp
    func link(_ path: String, to target: String) throws { try manager.createSymbolicLink(atPath: path, withDestinationPath: target) }

    // A link at the leaf, in the middle, dangling, and in place of an allowed root.
    try link(temporary + "/link", to: project + "/Sources")
    #expect(await tree.classify("rm -rf \(temporary)/link") == .red(.symbolicLink))
    #expect(await tree.classify("rm -rf \(temporary)/link/main.swift") == .red(.symbolicLink))
    #expect(await tree.classify("rm -rf \(temporary)/link/missing") == .red(.symbolicLink))
    try link(project + "/.next", to: "Sources")
    #expect(await tree.classify("rm -rf \(project)/.next") == .red(.symbolicLink))
    let brain = (tree.scratch as NSString).deletingLastPathComponent
    try manager.removeItem(atPath: tree.scratch)
    try link(tree.scratch, to: project)
    #expect(await tree.classify("rm -rf '\(brain)/scratch/Sources'", agent: .antigravity) == .red(.symbolicLink))
    try manager.removeItem(atPath: temporary)
    try link(temporary, to: project)
    #expect(await tree.classify("rm -rf \(temporary)/Sources") == .red(.symbolicLink))
    // A link inside the target is removed itself, never followed.
    try link(project + "/node_modules/pkg/link", to: project + "/Sources")
    #expect(await tree.classify("rm -rf \(project)/node_modules") == .yellow(.tempOrBuildCleanup, targets: [project + "/node_modules"]))

    // Tracked and unignored content.
    #expect(await tree.classify("rm -rf \(project)/.vite") == .red(.trackedFiles))
    #expect(await tree.classify("rm -rf \(project)/.swiftpm") == .red(.notIgnored))
    try tree.write(project + "/node_modules/pkg/forced.js", "x")
    try await tree.git("add", "-f", "node_modules/pkg/forced.js")
    #expect(await tree.classify("rm -rf \(project)/node_modules") == .red(.trackedFiles))

    // A nested repository inside the target, around it, and as the target.
    try tree.write(project + "/.build/checkouts/dep/.git/HEAD", "ref: refs/heads/main")
    try tree.write(project + "/.build/checkouts/dep/file", "x")
    #expect(await tree.classify("rm -rf \(project)/.build") == .red(.nestedRepository))
    #expect(await tree.classify("rm -rf \(project)/.build/checkouts/dep/file") == .red(.nestedRepository))
    #expect(await tree.classify("rm -rf \(project)/.build/checkouts/dep/.git") == .red(.nestedRepository))
    #expect(await tree.classify("rm -rf \(project)/.build/debug") == .yellow(.tempOrBuildCleanup, targets: [project + "/.build/debug"]))
    try manager.removeItem(atPath: project + "/.build/checkouts")

    // Worktrees: one inside the target (also when its `.git` file is gone), another chat's, and the chat's own.
    try await tree.git("worktree", "add", "-q", "--detach", ".build/verification")
    #expect(await tree.classify("rm -rf \(project)/.build") == .red(.nestedRepository))
    try manager.removeItem(atPath: project + "/.build/verification/.git")
    #expect(await tree.classify("rm -rf \(project)/.build") == .red(.foreignWorktree))
    #expect(await tree.classify("rm -rf \(project)/.build/verification/Sources") == .red(.foreignWorktree))
    try await tree.git("worktree", "add", "-q", "--detach", tree.foreign)
    try tree.write(tree.foreign + "/.build/a.o", "x")
    #expect(await tree.classify("rm -rf \(tree.foreign)/.build") == .red(.outsideAllowedRoots))
    #expect(await tree.classify("rm -rf \(tree.foreign)/.build", root: tree.foreign) == .yellow(.tempOrBuildCleanup, targets: [tree.foreign + "/.build"]))
    #expect(await tree.classify("rm -rf \(project)/.build/debug", root: tree.foreign) == .red(.outsideAllowedRoots))

    // Without a repository nothing proves that the folder holds no sources.
    let plain = tree.base.path + "/plain"
    try tree.write(plain + "/.build/a.o", "x")
    #expect(await tree.classify("rm -rf \(plain)/.build", root: plain) == .red(.gitUnavailable))
}

/// The repository's own configuration names programs; the checks must not run them.
@Test func coordinatorClassifierRunsNoProgramFromTheRepositoryConfiguration() async throws {
    let tree = try await Tree()
    defer { tree.remove() }
    let marker = tree.base.path + "/ran", script = tree.base.path + "/monitor"
    try tree.write(script, "#!/bin/sh\ntouch \(marker)\n")
    try installFixtureExecutable(at: URL(fileURLWithPath: script))
    try await tree.git("config", "core.fsmonitor", script)
    #expect(await tree.classify("rm -rf \(tree.project)/.build") == .yellow(.tempOrBuildCleanup, targets: [tree.project + "/.build"]))
    #expect(!FileManager.default.fileExists(atPath: marker))
}

/// What real shells delete for an accepted command lies in the predicted targets, and those lie in the allowed roots.
@Test(arguments: ["/bin/bash", "/bin/zsh"]) func coordinatorClassifierPredictsWhatTheShellDeletes(shell: String) async throws {
    for template in golden.filter(\.yellow).map(\.command) {
        let tree = try await Tree()
        defer { tree.remove() }
        let usesQuotedTemp = template.contains("@Q")
        let tempRoot = usesQuotedTemp ? tree.temporary : tree.plainTemp
        let command = template
            .replacingOccurrences(of: "@P", with: tree.project)
            .replacingOccurrences(of: "@T", with: tree.plainTemp)
            .replacingOccurrences(of: "@Q", with: tree.temporary)
            .replacingOccurrences(of: "@S", with: tree.scratch)
        guard case .yellow(_, let targets) = await tree.classify(tree.metadata(command, tempRoot: tempRoot), agent: .antigravity) else {
            Issue.record("\(template) is red"); continue
        }
        let before = tree.entries()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = shell.hasSuffix("zsh") ? ["-f", "-c", command] : ["--noprofile", "--norc", "-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: tree.project)
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        let after = tree.entries(), deleted = before.subtracting(after)
        #expect(after.isSubset(of: before), "\(template)")
        // `rm -r` of a missing path fails and deletes nothing; every other row deletes something.
        #expect(deleted.isEmpty == template.contains("missing"), "\(template)")
        #expect(deleted.allSatisfy { path in targets.contains { path == $0 || path.hasPrefix($0 + "/") } }, "\(template): \(deleted)")
        let roots = [tempRoot, tree.scratch] + Classifier.cacheFolders.map { tree.project + "/" + $0 }
        #expect(targets.allSatisfy { target in roots.contains { target == $0 || target.hasPrefix($0 + "/") } }, "\(template)")
        #expect(!targets.contains(tempRoot) && !targets.contains(tree.scratch))
    }
}
