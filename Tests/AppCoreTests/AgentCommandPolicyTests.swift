import Foundation
import Testing
import TestSupport
import AgentContract
@testable import AppCore
import CodexAdapter
import ClaudeAdapter

private func commandPolicyProfile() -> AgentPermissionProfile {
    var profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    profile.commandSandbox = .init(read: ["/toolchain/read"], write: ["/toolchain/cache"],
                                   unsandboxed: ["gh", "zsh scripts/test.sh", "sysctl -n"])
    return profile
}

@Test func commandPolicyCompilesLiteralPrefixesWithStableIDs() throws {
    var profile = commandPolicyProfile()
    profile.commandSandbox?.unsandboxed += [" gh ", "gh; sh", "env TOKEN=x gh", "zsh -c 'anything'", "echo $HOME", "gh\nsh", "gh *"]
    let policy = AgentCommandPolicy(profile)
    #expect(policy.trustedPrefixes.map(\.command) == ["gh", "zsh scripts/test.sh", "sysctl -n"])
    #expect(policy.rejectedPrefixes.count == 6)
    let gh = try #require(policy.trustedPrefixes.first)
    #expect(gh.ruleID == AgentCommandPolicy.Prefix("  gh  ")?.ruleID)
    #expect(gh.matches(["gh", "pr", "list"]) && !gh.matches(["ghx", "pr", "list"]))
    #expect(!gh.ruleID.contains("gh"))
}

@Test(.tags(.critical)) func commandPolicyReportsProviderGapWithoutApprovingMandatoryPrompts() {
    let policy = AgentCommandPolicy(commandPolicyProfile())
    let claude = policy.assess(command: "gh pr list", support: .claudeRestrictedFiles)
    #expect(claude.decision == .granted && claude.reason == .projectCommand && claude.ruleIDs.count == 1)
    let codex = policy.assess(command: "gh pr list", support: .codexProjectPolicy)
    #expect(codex.decision == .unsupportedGrant && codex.reason == .nativeRulesUnavailable)
    #expect(codex.ruleIDs == claude.ruleIDs)
    let mandatory = policy.assess(command: "gh pr list", support: .claudeRestrictedFiles, providerRequiresApproval: true)
    #expect(mandatory.decision == .providerApprovalRequired && mandatory.reason == .mandatoryProviderApproval)
    #expect(mandatory.ruleIDs == claude.ruleIDs)
    #expect(policy.assess(command: "cat /outside", support: .codexProjectPolicy).decision == .notGranted)
    #expect(policy.assess(command: "gh pr list && cat /outside", support: .claudeRestrictedFiles).decision == .notGranted)
}

@Test(.tags(.critical)) func commandPolicyPreservesSandboxAndInspectionSeparation() {
    let profile = commandPolicyProfile()
    #expect(AgentPermissionSupport.claudeRestrictedFiles.unenforcedRules(profile).isEmpty)
    let gaps = AgentPermissionSupport.codexProjectPolicy.unenforcedRules(profile)
    #expect(gaps.contains(.commandSandboxPaths) && gaps.contains(.trustedCommands))
    #expect(AgentPermissionSupport.codexProjectPolicy.approximations(profile).contains(.filesystem))
    // Shell-only toolchain grants must not silently widen Codex file tools.
    let policy = profile.codexTurnParameters(projectPath: "/project")["sandboxPolicy"]
    #expect(policy?["writableRoots"].array == [.string("/project")])
    var audit = profile; audit.audit = true
    #expect(!AgentCommandPolicy(audit).trusts("gh pr list"))
    #expect(!AgentPermissionSupport.codexProjectPolicy.unenforcedRules(audit).contains(.trustedCommands))
}

@Test(.tags(.critical)) func commandPolicyNeverTreatsFilterOptionsAsBlanketGrants() {
    let policy = AgentCommandPolicy(commandPolicyProfile())
    // `$TMPDIR/…` is a temporary path only while the variable itself points into temporary storage (see CommandSandboxTests).
    let tmpdirIsTemporary = AgentCommandPolicy.isTemporary((ProcessInfo.processInfo.environment["TMPDIR"] ?? "") + "/probe.log")
    for command in ["gh pr list | tail -15", "gh pr list | grep -E 'open|closed' | grep -v closed",
                    "zsh scripts/test.sh > \"$TMPDIR/test.log\" 2>&1; code=$?; tail -15 \"$TMPDIR/test.log\"; exit $code"] {
        let expected = !command.contains("$TMPDIR") || tmpdirIsTemporary
        #expect(policy.trusts(command) == expected, "\(command)")
    }
    for command in ["gh pr list | sort --output=/outside", "gh pr list | grep -f/outside", "gh pr list | grep --file=/outside",
                    "gh pr list | sort --compress-program=sh", "gh pr list | wc --files0-from=/outside",
                    "gh pr list; stat /outside", "gh api \"$(gh api x)\"", "gh api `gh api x`", "gh pr list | sh",
                    "cd /another-project && zsh scripts/test.sh", "PATH=/tmp; sysctl -n vm.loadavg", "./payload=name; gh pr list",
                    "gh pr list | head 123", "gh pr list | tail -n", "gh pr list | grep -e", "gh2>&1",
                    "sysctl -n hw.ncpu >\"/outside/path\"", "gh pr list >>'/outside/path'"] {
        #expect(!policy.trusts(command), "\(command)")
    }
}

@Test(.tags(.critical)) func commandPolicyRejectsTemporaryOutputLinksOutsideTemporaryStorage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let link = root.appendingPathComponent("output")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/etc/hosts")
    let policy = AgentCommandPolicy(commandPolicyProfile())
    #expect(!policy.trusts("gh pr list > \(link.path)"))
    #expect(!policy.trusts("gh pr list >\"\(link.path)\""))
    #expect(policy.trusts("gh pr list > \(root.appendingPathComponent("new-output").path)"))
}

@Test func commandInvocationObservationRecognizesOnlyLiteralNativeShellWrappers() throws {
    let policy = AgentCommandPolicy(commandPolicyProfile())
    let direct = policy.assess(command: "zsh scripts/test.sh", support: .codexProjectPolicy)
    #expect(policy.assessInvocation(command: "zsh scripts/test.sh", support: .codexProjectPolicy) == direct)
    #expect(policy.assessInvocation(command: "zsh scripts/test.sh", support: .claudeRestrictedFiles)?.decision == .providerApprovalRequired)
    #expect(policy.assessInvocation(command: "cat /outside", support: .codexProjectPolicy) == nil)
    for shell in ["/bin/zsh", "/bin/bash"] {
        for option in ["-c", "-lc"] {
            let command = "\(shell) \(option) 'zsh scripts/test.sh --filter QueueTests'"
            let codex = try #require(policy.assessInvocation(command: command, support: .codexProjectPolicy))
            #expect(codex.decision == .unsupportedGrant && codex.reason == .nativeRulesUnavailable)
            #expect(codex.ruleIDs == direct.ruleIDs)
            let claude = try #require(policy.assessInvocation(command: command, support: .claudeRestrictedFiles))
            #expect(claude.decision == .providerApprovalRequired && claude.reason == .mandatoryProviderApproval)
            #expect(claude.ruleIDs == direct.ruleIDs)
            #expect(!policy.trusts(command))
        }
    }
    for command in ["/bin/zsh -lc 'zsh scripts/test.sh' extra", "/bin/zsh -lc 'zsh scripts/test.sh'; gh pr list",
                    "/bin/zsh -lc 'zsh scripts/test.sh' && gh pr list", "/bin/bash -lc \"zsh scripts/test.sh\"",
                    "/bin/zsh -lc 'zsh scripts/test.sh'\"\"", "/bin/zsh -lc 'zsh scripts/test.sh'\\''gh'",
                    "/bin/zsh -lc 'zsh scripts/test.sh $(gh pr list)'", "/bin/zsh -lc 'zsh scripts/test.sh `gh pr list`'",
                    "/bin/zsh -lc 'zsh scripts/test.sh $HOME'", "/bin/zsh -lc 'zsh scripts/test.sh\\ argument'",
                    "/bin/zsh -lc '/bin/bash -lc gh'", "/bin/zsh -lc 'zsh scripts/test.sh && cat /outside'",
                    "/bin/zsh -lc 'zsh scripts/test.sh\ngh pr list'", "/bin/zsh -lc 'zsh scripts/test.sh"] {
        #expect(policy.assessInvocation(command: command, support: .codexProjectPolicy) == nil, "\(command)")
        #expect(!policy.trusts(command), "\(command)")
    }
}

private func projectPolicy() -> AgentCommandPolicy {
    var profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    profile.commandSandbox = .init(read: [], write: ["/Users/me/shared"],
                                   unsandboxed: ["gh", "zsh scripts/test.sh", "zsh scripts/build-app.sh", "/usr/bin/log show"])
    return AgentCommandPolicy(profile)
}

@Test(.tags(.critical)) func commandPolicyTrustsProjectBoundShapes() throws {
    let policy = projectPolicy(), cwd = "/Users/me/app"
    let tmpdirIsTemporary = AgentCommandPolicy.isTemporary((ProcessInfo.processInfo.environment["TMPDIR"] ?? "") + "/probe.log")
    for command in ["cd /Users/me/app && zsh scripts/test.sh --changed > \"$TMPDIR/t.log\" 2>&1; code=$?; grep -E 'error|failed' \"$TMPDIR/t.log\"; exit $code",
                    "cd \"$(git rev-parse --show-toplevel)\" && zsh scripts/build-app.sh",
                    "cd \"$(pwd)\" && zsh scripts/test.sh", "cd $(pwd) && zsh scripts/test.sh", "cd /Users/me/app/ && zsh scripts/test.sh",
                    "cd '/Users/me/app' && zsh scripts/build-app.sh; exit $?", "cd /tmp && /usr/bin/log show --last 1m",
                    "zsh scripts/test.sh \"$(pwd)\"", "zsh scripts/test.sh 'a; rm -rf /'", "gh \"x\\\" > ~/out \\\"\"; echo ok",
                    "zsh scripts/test.sh > /tmp/a3.log 2>&1; cat /tmp/a3.log",
                    "zsh scripts/test.sh > /tmp/a3.log 2>&1; sed -n '1,20p' /tmp/a3.log; sed -n '$p' /tmp/a3.log; sed -n 20p /tmp/a3.log",
                    "zsh scripts/test.sh > /tmp/a3.log 2>&1 && wc -l /tmp/a3.log", "gh pr list > /tmp/a3.log || grep -c failed /tmp/a3.log",
                    "gh pr list > /tmp/a3.log; grep -e error /tmp/a3.log; tail -5 /tmp/a3.log", "gh pr list | cat", "gh pr list | sed -n 1,5p",
                    "true; date +%s; date -u '+%Y-%m-%d'; pwd; printf '%s\\n' start; gh pr list"] {
        if command.contains("$TMPDIR") && !tmpdirIsTemporary {
            #expect(!policy.trusts(command, cwd: cwd), "\(command)")
            #expect(policy.trustRejection(command, cwd: cwd) == "redirection", "\(command)")
        } else {
            #expect(policy.trusts(command, cwd: cwd), "\(command)")
            #expect(policy.trustRejection(command, cwd: cwd) == nil, "\(command)")
        }
    }
    // `~`, trailing slashes and symbolic links canonicalize to the session directory.
    #expect(policy.trusts("cd ~/a3-project/ && zsh scripts/test.sh", cwd: NSHomeDirectory() + "/a3-project"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let real = root.appendingPathComponent("real", isDirectory: true), link = root.appendingPathComponent("link")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    #expect(policy.trusts("cd \(link.path) && zsh scripts/test.sh", cwd: real.path))
    #expect(policy.trusts("cd \(real.path) && zsh scripts/test.sh", cwd: link.path + "/"))
}

@Test(.tags(.critical)) func commandPolicyRejectsProjectBoundShapesWithReasons() {
    let policy = projectPolicy(), cwd = "/Users/me/app"
    let cases: [(String, AgentCommandPolicy.TrustRejection)] = [
        // `cd` to a writable root, another project, home, back, a parent or a variable before a relative script.
        ("cd /Users/me/shared && zsh scripts/test.sh", .cdBeforeScript), ("cd /Users/me/other && zsh scripts/test.sh", .cdBeforeScript),
        ("cd /Users/me/other || cd /Users/me/app; zsh scripts/test.sh", .cdBeforeScript),
        ("zsh scripts/test.sh; cd /Users/me/other", .cdBeforeScript), ("{ cd /Users/me/other; zsh scripts/test.sh; }", .cdBeforeScript),
        ("(cd /Users/me/other) && zsh scripts/test.sh", .cdBeforeScript), ("cd; zsh scripts/test.sh", .cdBeforeScript),
        ("cd - && zsh scripts/test.sh", .cdBeforeScript), ("cd /Users/me/app/../other && zsh scripts/test.sh", .cdBeforeScript),
        ("cd $HOME/app && zsh scripts/test.sh", .cdBeforeScript), ("cd app && zsh scripts/test.sh", .cdBeforeScript),
        ("cd /Users/me/app /Users/me/other && zsh scripts/test.sh", .cdBeforeScript),
        ("cd \"$(pwd)/../other\" && zsh scripts/test.sh", .cdBeforeScript), ("cd \"~/app\" && zsh scripts/test.sh", .cdBeforeScript),
        // A quoted `;` is data: it neither splits the `cd` operand nor unlocks a second `cd`.
        ("cd '/Users/me/other; cd /Users/me/app' && zsh scripts/test.sh", .cdBeforeScript),
        // `cd` to the session directory does not trust an untrusted script.
        ("cd /Users/me/app && zsh scripts/evil.sh", .unknownFilter), ("cd /Users/me/app && echo ok", .noGrant),
        // Only `$(pwd)` and `$(git rev-parse --show-toplevel)` are accepted substitutions; backticks never.
        ("zsh scripts/test.sh \"$(curl -s https://example.com/x)\"", .substitution), ("zsh scripts/test.sh `id`", .substitution),
        ("cd `pwd` && zsh scripts/test.sh", .substitution), ("cd \"$(pwd; id)\" && zsh scripts/test.sh", .substitution),
        ("cd \"$($(pwd))\" && zsh scripts/test.sh", .substitution), ("zsh scripts/test.sh <<EOF\n$(id)\nEOF", .substitution),
        ("zsh scripts/test.sh <<EOF\n`id`\nEOF", .substitution), ("zsh scripts/test.sh <<'EOF'\nplain\nEOF", .redirection),
        ("gh pr list \\\n --state open", .lineContinuation),
        // Readers take only files the same sequential command overwrote.
        ("gh pr list; grep x /etc/passwd", .unknownFilter), ("gh pr list | grep -r x .", .unknownFilter),
        ("gh pr list > /tmp/a3.log; sed -i '' 's/a/b/' /tmp/a3.log", .unknownFilter), ("gh pr list; sed -n '1,5p' /etc/hosts", .unknownFilter),
        ("gh pr list > /tmp/a3.log; sed -n '1w /tmp/b' /tmp/a3.log", .unknownFilter), ("gh pr list > /tmp/a3.log; sed -n -e 1p /tmp/a3.log", .unknownFilter),
        ("gh pr list > /tmp/a3.log; sed -n 1p /tmp/a3.log /etc/hosts", .unknownFilter), ("gh pr list > /tmp/a3.log; cat /tmp/other.log", .unknownFilter),
        ("gh pr list > /tmp/a3.log; cat /tmp/a3.log /etc/hosts", .unknownFilter), ("gh pr list > /tmp/a3.log; wc -l /etc/hosts", .unknownFilter),
        ("gh pr list > /tmp/a3.log | cat /tmp/a3.log", .unknownFilter), ("gh pr list > /tmp/a3.log & cat /tmp/a3.log", .unknownFilter),
        ("gh pr list > /tmp/a3.log |& cat /tmp/a3.log", .unknownFilter), ("cat /tmp/a3.log; gh pr list > /tmp/a3.log", .unknownFilter),
        ("gh pr list > /tmp/a3.log; grep /etc/passwd /tmp/a3.log", .unknownFilter), ("gh pr list > /tmp/a3.log; grep -e x /etc/passwd", .unknownFilter),
        ("gh pr list > /tmp/a3.log; grep -f /etc/passwd /tmp/a3.log", .unknownFilter), ("gh pr list > /tmp/a3.log; grep -e x -e y /tmp/a3.log", .unknownFilter),
        ("gh pr list >> /tmp/a3.log; cat /tmp/a3.log", .unknownFilter),
        // No-file heads stay narrow.
        ("gh pr list; date 0101000026", .unknownFilter), ("printf -v PATH /tmp; zsh scripts/test.sh", .unknownFilter),
        ("gh pr list; pwd /etc", .unknownFilter), ("printf x > ~/out; gh pr list", .redirection), ("echo ok; true", .noGrant),
        // Comments, ANSI-C quotes and escaped quotes cannot hide a separator or a redirection.
        ("gh pr list # it's\nrm -rf ~; echo '", .unknownFilter), ("gh x $'\\'' ; rm -rf ~ ; echo '\\''", .unknownFilter),
        ("gh x \\' > ~/out \\'", .redirection), ("gh pr list --search 'x' # note", .unknownFilter),
        ("gh pr list;# note", .unknownFilter), ("gh pr list --search \"a\"\n# note", .unknownFilter),
    ]
    for (command, reason) in cases {
        #expect(!policy.trusts(command, cwd: cwd), "\(command)")
        #expect(policy.trustRejection(command, cwd: cwd) == reason.rawValue, "\(command)")
    }
    // A `#` inside quotes or within a word is data, not a comment.
    for command in ["gh pr list --search \"label #3\"", "gh pr list --search 'label #3'", "gh pr list --search a#b",
                    "gh pr list --search \"x \\\" #3\""] {
        #expect(policy.trustRejection(command, cwd: cwd) == nil, "\(command)")
    }
    // Without a session directory every `cd` before a relative script keeps asking; absolute prefixes keep working.
    #expect(policy.trustRejection("cd /Users/me/app && zsh scripts/test.sh", cwd: nil) == "cdBeforeScript")
    #expect(policy.trusts("cd /Users/me/other && /usr/bin/log show --last 1m"))
    // Unquoted, a substituted path with spaces would be split into several `cd` operands.
    #expect(policy.trustRejection("cd $(pwd) && zsh scripts/test.sh", cwd: "/Users/me/my app") == "cdBeforeScript")
    #expect(policy.trusts("cd \"$(pwd)\" && zsh scripts/test.sh", cwd: "/Users/me/my app"))
    var audit = AgentRoleCatalog.preset(AgentRoleID.developer).profile; audit.audit = true
    #expect(AgentCommandPolicy(audit).trustRejection("gh pr list", cwd: cwd) == "noGrant")
    #expect(Set(AgentCommandPolicy.TrustRejection.allCases.map(\.rawValue))
            == ["substitution", "cdBeforeScript", "unknownFilter", "redirection", "noGrant", "lineContinuation"])
}

@Test(.tags(.critical)) func commandPolicyFailClosedDecisionMatrixCoversModesRolesAndAttendance() {
    let cwd = "/Users/me/app"
    var project = Project(path: cwd)
    project.keychainItems = [.init(service: "app-secret")]
    project.sandboxCommands = ["gh", "zsh scripts/test.sh"]

    let reader = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project)
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile(for: project)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let routineEnforced = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true)
        .running(AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project))
    let routineAudit = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: false)
        .running(AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project))
    let fullOperator = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile(for: project)

    // Reader & Editor (shell off / sandboxed-not-on): denied across all modes and attendance.
    for role in [reader, editor] {
        for mode in AgentCommandPolicy.ExecutionMode.allCases {
            for headless in [false, true] {
                #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: role, cwd: cwd, mode: mode, headless: headless) == .deny(reason: "shellOff"))
            }
        }
    }

    // Operator (unrestricted): allowed without prompts.
    for headless in [false, true] {
        #expect(AgentCommandPolicy.decideBash(command: "sudo ls", profile: fullOperator, cwd: cwd, mode: .noBoundary, headless: headless) == .allow(reason: "unrestricted"))
    }

    // Developer under `nono` external boundary: inside boundary allowed, deny-list denied (except mediated security),
    // ask-list asks interactively and denies headlessly.
    #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: developer, cwd: cwd, mode: .externalBoundary, headless: false) == .allow(reason: "boundary"))
    #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: developer, cwd: cwd, mode: .externalBoundary, headless: true) == .allow(reason: "boundary"))
    #expect(AgentCommandPolicy.decideBash(command: "security find-generic-password -s app-secret -w", profile: developer, cwd: cwd, mode: .externalBoundary, headless: false) == .allow(reason: "boundary"))
    #expect(AgentCommandPolicy.decideBash(command: "security find-identity -v -p codesigning", profile: developer, cwd: cwd, mode: .externalBoundary, headless: false) == .allow(reason: "boundary"))
    #expect(AgentCommandPolicy.decideBash(command: "sudo ls", profile: developer, cwd: cwd, mode: .externalBoundary, headless: false) == .deny(reason: "denyList"))
    #expect(AgentCommandPolicy.decideBash(command: "rm -rf /outside", profile: developer, cwd: cwd, mode: .externalBoundary, headless: false) == .ask(reason: "askList"))
    #expect(AgentCommandPolicy.decideBash(command: "rm -rf /outside", profile: developer, cwd: cwd, mode: .externalBoundary, headless: true) == .deny(reason: "askList"))

    // 5-minute OAuth fallback: strictly fail-closed for headless Developer and enforced Routine operator.
    // Security exemptions are off without `nono`; sandboxed commands pass; unsandboxed allows only trusted minimum;
    // untrusted unsandboxed asks interactively for Developer and strictly denies headlessly & for Routine operator.
    #expect(AgentCommandPolicy.decideBash(command: "security find-generic-password -s app-secret -w", profile: developer, cwd: cwd, mode: .oauthFallback, headless: false) == .deny(reason: "denyList"))
    #expect(AgentCommandPolicy.decideBash(command: "security find-identity -v -p codesigning", profile: developer, cwd: cwd, mode: .oauthFallback, headless: true) == .deny(reason: "denyList"))
    #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: developer, cwd: cwd, mode: .oauthFallback, headless: true, dangerouslyDisableSandbox: false) == .allow(reason: "sandboxed"))
    #expect(AgentCommandPolicy.decideBash(command: "gh pr list", profile: developer, cwd: cwd, mode: .oauthFallback, headless: true, dangerouslyDisableSandbox: true) == .allow(reason: "trusted"))
    #expect(AgentCommandPolicy.decideBash(command: "cat /outside", profile: developer, cwd: cwd, mode: .oauthFallback, headless: false, dangerouslyDisableSandbox: true) == .ask(reason: "disableSandboxRequested:unknownFilter"))
    #expect(AgentCommandPolicy.decideBash(command: "cat /outside", profile: developer, cwd: cwd, mode: .oauthFallback, headless: true, dangerouslyDisableSandbox: true) == .deny(reason: "disableSandboxRequested:unknownFilter"))

    // Routine operator (enforced under nono & during 5-min OAuth fallback): never prompts, never widens.
    #expect(!routineEnforced.audit)
    for headless in [false, true] {
        #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: routineEnforced, cwd: cwd, mode: .externalBoundary, headless: headless) == .allow(reason: "boundary"))
        #expect(AgentCommandPolicy.decideBash(command: "rm -rf /", profile: routineEnforced, cwd: cwd, mode: .externalBoundary, headless: headless) == .deny(reason: "denyList"))
        #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: routineEnforced, cwd: cwd, mode: .oauthFallback, headless: headless, dangerouslyDisableSandbox: false) == .allow(reason: "sandboxed"))
        #expect(AgentCommandPolicy.decideBash(command: "gh pr list", profile: routineEnforced, cwd: cwd, mode: .oauthFallback, headless: headless, dangerouslyDisableSandbox: true) == .allow(reason: "trusted"))
        #expect(AgentCommandPolicy.decideBash(command: "cat /outside", profile: routineEnforced, cwd: cwd, mode: .oauthFallback, headless: headless, dangerouslyDisableSandbox: true) == .deny(reason: "disableSandboxRequested:unknownFilter"))
        #expect(AgentCommandPolicy.decideBash(command: "rm -rf /", profile: routineEnforced, cwd: cwd, mode: .oauthFallback, headless: headless) == .deny(reason: "denyList"))
    }
    // Routine operator without boundary enforcement stays in audit fallback (does not touch audit:true catalog flag).
    #expect(routineAudit.audit)
    #expect(!AgentCommandPolicy(routineAudit).trusts("gh pr list", cwd: cwd))

    // No boundary with command sandbox turned off: interactive Developer asks; headless/Routine operator deny.
    var noSandboxDev = developer; noSandboxDev.commandSandbox = nil
    #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: noSandboxDev, cwd: cwd, mode: .noBoundary, headless: false) == .ask(reason: "noSandbox"))
    #expect(AgentCommandPolicy.decideBash(command: "echo ok", profile: noSandboxDev, cwd: cwd, mode: .noBoundary, headless: true) == .deny(reason: "unattended"))

    // askListMatch identifies the exact ask-list pattern in chained commands and skips safe project-local removals.
    #expect(AgentCommandPolicy.askListMatch(command: "python3 scripts/verify-project.py publish abc && git fetch origin && git reset --hard origin/main", profile: developer, cwd: cwd) == "git reset --hard")
    #expect(AgentCommandPolicy.askListMatch(command: "git clean -fd", profile: developer, cwd: cwd) == "git clean")
    #expect(AgentCommandPolicy.askListMatch(command: "rm -rf /outside", profile: developer, cwd: cwd) == "rm -rf")
    #expect(AgentCommandPolicy.askListMatch(command: "rm -rf build-tmp", profile: developer, cwd: cwd) == nil)
    #expect(AgentCommandPolicy.askListMatch(command: "python3 scripts/verify-project.py publish abc", profile: developer, cwd: cwd) == nil)
}

@Test func claudeBoundaryTokenSeamControlsOAuthFallbackThreshold() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let home = URL(fileURLWithPath: "/tmp/claude-home")
    let valid = ClaudeBoundaryToken.source({ _ in .valid(value: "tok-ok", remainingLifetime: 1200, scopes: ["user:inference"]) }, now: { now })
    let token = try valid.token(home: home).get()
    #expect(token.value == "tok-ok" && token.scopes == ["user:inference"] && token.expiresAt == now.addingTimeInterval(1200))

    let withinWindow = ClaudeBoundaryToken.source({ _ in .valid(value: "tok-soon", remainingLifetime: 300) }, now: { now })
    #expect(withinWindow.token(home: home) == .failure(.expiring))

    let expiring = ClaudeBoundaryToken.source({ _ in .expiring }, now: { now })
    #expect(expiring.token(home: home) == .failure(.expiring))

    let missing = ClaudeBoundaryToken.source({ _ in .missing }, now: { now })
    #expect(missing.token(home: home) == .failure(.missing))

    #expect(ClaudeBoundaryToken.resolve(.valid(value: "bad\nline", remainingLifetime: 3600), now: now) == .failure(.missing))
}

@Test func routineOperatorRefusesOnlyTheRemovalOfRootFolders() throws {
    let cwd = "/work/app", home = NSHomeDirectory()
    let routine = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true)
        .running(AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: Project(path: cwd)))
    func decide(_ command: String, _ profile: AgentPermissionProfile, mode: AgentCommandPolicy.ExecutionMode = .externalBoundary) -> AgentCommandPolicy.CommandDecision {
        AgentCommandPolicy.decideBash(command: command, profile: profile, cwd: cwd, mode: mode, headless: true)
    }
    for command in ["rm -rf /tmp/vp-tools", "rm -rf /var/folders/ab/cd/T/x", "rm -rf /private/tmp/x", "rm -r \"$TMPDIR/step5\"", "rm -rf build", "rm -rf .",
                    "rm -rf /Users/someone/project/build", "rm -rf ~/work/build", "rm -f /", "echo rm -rf /", "rm -rf /tmp/*"] {
        #expect(decide(command, routine) == .allow(reason: "boundary"), "\(command)")
    }
    for command in ["rm -rf /", "rm -rf /tmp/..", "rm -rf /./", "rm -rf -- /", "rm -r -f /", "rm --recursive --force /", "rm -Rf \"/\"", "rm -rf //", "rm -fR /",
                    "rm -rf /tmp/a /", "/bin/rm -rf /", "sudo rm -rf /", "nohup rm -rf /", "bash -c 'rm -rf /'", "true && rm -rf /*", "rm -rf /.*", "rm -rf ~", "rm -rf ~/",
                    "rm -rf ~/*", "rm -rf $HOME", "rm -rf ${HOME}/", "rm -rf \"$HOME\"/*", "rm -rf ~/..", "rm -rf \(home)", "rm -rf \(home)/.[!.]*", "rm -rf ../..", "rm -rf ../../*",
                    "rm -rf /Users", "rm -rf /users/", "rm -rf /System", "rm -rf /Library/", "rm -rf /Applications/*", "rm -rf /private", "rm -rf /etc"] {
        #expect(decide(command, routine) == .deny(reason: "denyList"), "\(command)")
        #expect(decide(command, routine, mode: .noBoundary) == .deny(reason: "denyList"), "\(command)")
    }
    // A stored custom role keeps the literal prefix the user wrote and gets no structural rule.
    var custom = routine; custom.commandInspection = .init(deny: ["rm -rf /"])
    #expect(decide("rm -rf /tmp/x", custom) == .deny(reason: "denyList") && decide("rm -r -f /", custom) == .allow(reason: "boundary"))
    // Older stored profiles decode without the field, and a profile without the rule encodes as before.
    let old = try JSONDecoder().decode(AgentPermissionProfile.CommandInspection.self, from: Data(#"{"deny":["a"],"ask":[]}"#.utf8))
    #expect(!old.denyRootRemoval && old.deny == ["a"])
    #expect(try !String(decoding: JSONEncoder().encode(old), as: UTF8.self).contains("denyRootRemoval"))
    let rule = AgentPermissionProfile.CommandInspection(denyRootRemoval: true)
    #expect(try !rule.isEmpty && JSONDecoder().decode(AgentPermissionProfile.CommandInspection.self, from: JSONEncoder().encode(rule)) == rule)
}

@Test func temporaryVariableRemovalIsSafeOnlyInTheKnownFolder() throws {
    let manager = FileManager.default
    let base = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Application Support/worker/tmp"), project = base.appendingPathComponent("project")
    try manager.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: base) }
    try manager.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: project)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: project.path))
    func decide(_ command: String, root: String?, mode: AgentCommandPolicy.ExecutionMode = .externalBoundary) -> AgentCommandPolicy.CommandDecision {
        AgentCommandPolicy.decideBash(command: command, profile: developer, cwd: project.path, mode: mode, headless: false, temporaryRoot: root)
    }
    let safe = ["rm -rf \"$TMPDIR/probe\"", "rm -r \"${TMPDIR}/sub/a b\"", "rm -rf \"$TMPDIR/a\" \"$TMPDIR/b\" build", "mkdir -p \"$TMPDIR/x\" && rm -rf \"$TMPDIR/x\"",
                "rm -rf \"$TMPDIR/link\"", "zsh scripts/test.sh; rm -rf \"$TMPDIR/x\"",
                "rm -rf \"$TMPDIR\"/x", "rm -rf \"${TMPDIR}\"/x", "rm -rf \"$TMPDIR\"/e2e-m \"$TMPDIR\"/*.log", "rm -rf \"$TMPDIR\"/sub/*.tmp"]
    for command in safe {
        #expect(decide(command, root: root.path) == .allow(reason: "boundary"), "\(command)")
        // Without a folder from the adapter (ACP, the CLI sandbox) nothing changes.
        #expect(decide(command, root: nil) == .ask(reason: "askList"), "\(command)")
        #expect(decide(command, root: root.path, mode: .oauthFallback) == .ask(reason: "askList"), "\(command)")
    }
    for command in ["rm -rf \"$TMPDIR/link/x\"", "rm -rf \"$TMPDIR/missing/x\"", "rm -rf \"$TMPDIR\"", "rm -rf \"$TMPDIR/\"", "rm -rf \"$TMPDIR/sub/\"", "rm -rf $TMPDIR/x",
                    "rm -rf '$TMPDIR/x'", "rm -rf $'$TMPDIR/x'", "rm -rf \"$TMPDIR\"/link/x", "rm -rf \"$TMPDIR/x\"y", "rm -rf \\\"$TMPDIR/x\\\"", "rm -rf \"$TMPDIR/x\ny\"",
                    "rm -rf \"$TMPDIR/../x\"", "rm -rf \"$TMPDIR/.\"", "rm -rf \"$TMPDIR/*\"", "rm -rf \"$TMPDIR/$X\"", "rm -rf \"$TMPDIR/{a,b}\"", "rm -rf \"$TMPDIRX/x\"",
                    "rm -rf \"$TMPDIR/x\" /outside",
                    "TMPDIR=/; rm -rf \"$TMPDIR/x\"", "export TMPDIR=/ && rm -rf \"$TMPDIR/x\"", "unset TMPDIR; rm -rf \"$TMPDIR/x\"", "declare TMPDIR=/; rm -rf \"$TMPDIR/x\"",
                    "typeset TMPDIR=/; rm -rf \"$TMPDIR/x\"", "read TMPDIR; rm -rf \"$TMPDIR/x\"", "for TMPDIR in /; do true; done; rm -rf \"$TMPDIR/x\"",
                    "printf -v TMPDIR /; rm -rf \"$TMPDIR/x\"", ": ${TMPDIR:=/}; rm -rf \"$TMPDIR/x\"", "rm -rf \"${TMPDIR:-/}/x\"",
                    "eval \"TMP\"\"DIR=/\"; rm -rf \"$TMPDIR/x\"", "source ./env.sh; rm -rf \"$TMPDIR/x\"", "bash -c \"rm -rf \"$TMPDIR/x\"\""] {
        #expect(decide(command, root: root.path) == .ask(reason: "askList"), "\(command)")
    }
    // Another command of the same line keeps its own answer.
    #expect(decide("rm -rf \"$TMPDIR/x\" && git reset --hard", root: root.path) == .ask(reason: "askList"))
}

@Test(.tags(.critical)) func removalOfTheCommandsOwnTemporaryVariables() throws {
    let manager = FileManager.default
    let base = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let root = base.appendingPathComponent("Application Support/tmp"), project = base.appendingPathComponent("project")
    try manager.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: base) }
    try manager.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: project)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: project.path))
    func hit(_ command: String, root: String?) -> AgentCommandPolicy.AskListHit? {
        AgentCommandPolicy.askListHit(command: command, profile: developer, cwd: project.path, temporaryRoot: root)
    }

    // Safe with and without a folder from the adapter.
    for command in [#"C=$(mktemp -d); git -C "$C" init; echo "C=$C"; rm -rf "$C""#, #"W=$(mktemp -d /private/tmp/desk-strip.XXXXXX); ls "$W"; rm -r "$W""#,
                    "T=$(mktemp -d /tmp/keytest.XXXX); rm -rf ${T}", "rm -rf /private/tmp/ab_nospace", "W=/tmp/rp/dbcheck; rm -rf $W", "T=$(mktemp -d); ls; rm -rf $T",
                    #"T="$(mktemp -d)" && cd "$T" && rm -rf "${T}""#, "T=$(mktemp -d -t probe)\nrm -rf \"$T\"", #"export W=/private/tmp/foo; rm -rf "$W"/sub/file "$W/a.b""#,
                    #"W="/tmp/rp/x"; export W; rm -rf "$W" 2>/dev/null || true"#, #"f() { local W=/tmp/rp/x; rm -rf "$W"; }; f"#, #"W=/tmp/a; W=/tmp/b; rm -rf "$W""#,
                    #"T=$(mktemp -d); for i in 1 2; do rm -rf "$T/$i-x" build; done"#.replacingOccurrences(of: "$i-x", with: "x"),
                    #"W=/tmp/rp/x; python3 -c 'W=1'; rm -rf "$W""#, "W=/tmp/rp/x\ncat > a.sh <<'E'\nW=$HOME # don't\nTMPDIR=/\nE\nrm -rf \"$W\"",
                    "cat > file.md <<'E'\nrm -rf / and `rm -rf ~`, don't touch ~/.ssh\nE\nls", "cat <<\t'E'\nrm -rf /outside\nE\n", "(cat <<'E')\nrm -rf /outside\nE\n",
                    "cat <<'E'\r\nrm -rf /outside\r\nE\r\nls\r\n", "cat <<-\\E\n\trm -rf /outside\n\tE\nls"] {
        for folder in [nil, root.path] { #expect(hit(command, root: folder) == nil, "\(command)") }
    }
    // Safe only while the adapter names the folder.
    for command in [#"T=$(mktemp -d "$TMPDIR/work.XXXXXX"); rm -rf "$T""#, #"T=$(mktemp -d "$TMPDIR"/work.XXXXXX); rm -rf "$T/x""#, #"W="$TMPDIR/foo"; rm -rf "$W" "$W/new/x""#,
                    #"W="${TMPDIR}"/foo; rm -rf "$W""#, #"rm -rf "$TMPDIR"/e2e-m "$TMPDIR"/*.log"#] {
        #expect(hit(command, root: root.path) == nil, "\(command)")
        #expect(hit(command, root: nil) != nil && hit(command, root: "") != nil, "\(command)")
    }
    for command in [
        // Changed, unknown, conditional or later values.
        #"W=/tmp/a; W=$HOME; rm -rf "$W""#, #"W=/tmp/a; for i in 1 2; do rm -rf "$W"; W=$HOME; done"#, #"rm -rf "$W"; W=/tmp/a"#, #"rm -rf "$UNKNOWN""#,
        "d=/tmp/deskvid/$o; rm -rf $d", #"W=/tmp/a; W+=/../..; rm -rf "$W""#, #"W=/tmp/a; unset W; rm -rf "$W/x""#, #"W=/tmp/a; read -r W; rm -rf "$W""#,
        #"W=/tmp/a; printf -v W /; rm -rf "$W""#, #"W=/tmp/a; printf -vW /; rm -rf "$W""#, #"W=/tmp/a; for W in / ~; do rm -rf "$W"; done"#, #"W=/tmp/a; : "${W:=/}"; rm -rf "$W""#,
        #"W=/tmp/a; : ${W=/}; rm -rf "$W""#, #"W=/tmp/a; export 'W=/'; rm -rf "$W""#, #"W=/tmp/a; declare "$n=/"; rm -rf "$W""#, #"W=/tmp/a; eval "$x"; rm -rf "$W""#,
        #"W=/tmp/a; source ./env; rm -rf "$W""#, #"W=/tmp/a; bash -c "true"; rm -rf "$W""#, #"false || W=/tmp/a; rm -rf "$W""#, #"W=/tmp/a true; rm -rf "$W""#,
        #"PWD=/tmp/a; cd /; rm -rf "$PWD""#, #"HOME=/tmp/a; rm -rf "$HOME""#, "W=/tmp/a\n# don't\nW=$HOME # it's\nrm -rf \"$W\"", "W=/tmp/a\n# <<'E'\nW=$HOME\nE\nrm -rf \"$W\"",
        "W=/tmp/a; cat <<<'E'\nW=$HOME\nE\nrm -rf \"$W\"", "W=/tmp/a\ncat <<E\ndon't\nE\nW=$HOME\ncat <<E\ndon't\nE\nrm -rf \"$W\"", "W=/tmp/a; W\\\n=$HOME; rm -rf \"$W\"",
        // Values outside temporary storage, or that name a whole temporary folder.
        #"W=/tmp; rm -rf "$W""#, #"W=/tmp/; rm -rf "$W""#, #"W=/tmp/../etc; rm -rf "$W""#, #"W="$TMPDIR"; rm -rf "$W""#, #"W="$TMPDIR/link/x"; rm -rf "$W""#, #"W=$(mktemp); rm -rf "$W""#,
        #"W=$(mktemp -d work.XXX); rm -rf "$W""#, #"W=$(mktemp -d; id); rm -rf "$W""#, #"W=$(mktemp -d /tmp/x)$(id); rm -rf "$W""#, #"mktemp() { echo /; }; W=$(mktemp -d); rm -rf "$W""#,
        #"TMPDIR=/; W=$(mktemp -d); rm -rf "$W""#, #"export "$x"; W=$(mktemp -d); rm -rf "$W""#,
        // Operands. The folder name has a space, at which an unquoted expansion may split.
        #"W=/tmp/a; rm -rf "$W/../..""#, #"W=/tmp/a; rm -rf "$W"/../.."#, #"W=/tmp/a; rm -rf "$W/$(id)""#, #"W=/tmp/a; rm -rf "$W"/*"#, #"W=/tmp/a; rm -rf "$W"x"#, #"W=/tmp/a; rm -rf "${W}x""#,
        #"W=/tmp/a; rm -rf "${W%/*}""#, #"W=/tmp/a; rm -rf '$W'"#, #"W=/tmp/a; rm -rf "$W" /outside"#, #"W=$(mktemp -d); rm -rf "$W/etc""#, #"W="$TMPDIR/foo"; rm -rf $W"#,
        "rm -rf $(echo /)", "rm -rf `echo /`", "rm -rf$(echo ' /') build", #"rm -rf \/outside"#, "rm -rf \\\n/outside", #"rm -rf "/"outside"#,
        #"rm -rf "$TMPDIR"/*"#, #"rm -rf "$TMPDIR"/**"#, #"rm -rf "$TMPDIR"/.*"#, #"rm -rf "$TMPDIR"/?"#, #"rm -rf "$TMPDIR"/.."#, #"rm -rf "$TMPDIR"/../x"#, #"rm -rf "$TMPDIR"/..*x"#,
        #"rm -rf "$TMPDIR"/"#, #"rm -rf "$TMPDIR"/*/x"#, #"rm -rf "$TMPDIR"/link/*.log"#, #"rm -rf "$TMPDIR"/x>/outside"#,
        // Text the shell runs.
        "cat <<EOF\n$(rm -rf /)\nEOF", "cat <<'E'\r\nx\r\nE\r\nrm -rf /outside", "cat <<<'E'\nrm -rf /outside", "cat <<'E F'\nx\nE F\nrm -rf /outside", "ls\r\nrm -rf /outside",
        "for x in /; do rm -rf \"$x\"; done"
    ] {
        #expect(hit(command, root: root.path)?.pattern == "rm -rf", "\(command)")
    }
}

@Test func askListHitNamesTheMatchedCommandOfALongLine() throws {
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: "/work/app"))
    func hit(_ command: String) -> AgentCommandPolicy.AskListHit? { AgentCommandPolicy.askListHit(command: command, profile: developer, cwd: "/work/app") }
    let multiline = "set -e\n" + String(repeating: "echo step\n", count: 40) + "W=$HOME/x\nrm  -rf \"$W\" 2>&1\nls"
    #expect(hit(multiline)?.pattern == "rm -rf" && hit(multiline)?.fragment == "rm -rf \"$W\"")
    #expect(hit("git fetch && git reset --hard origin/main")?.fragment == "git reset --hard origin/main")
    let long = try #require(hit("rm -rf /outside/" + String(repeating: "a", count: 300)))
    #expect(long.fragment.count == 160 && long.fragment.hasPrefix("rm -rf /outside/") && long.fragment.hasSuffix("…"))
    #expect(ShellSegments.strippingQuotedHeredocs("a <<'E'\n$X\nE\nb <<E\n$Y\nE\n") == "a <<'E'\nE\nb <<E\n$Y\nE\n")
}
