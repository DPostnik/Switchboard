import Foundation
import Testing
import TestSupport
import AgentContract
@testable import AppCore
@_spi(NativeProtocol) @testable import CodexAdapter

private func fixtureProject() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("project/.git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("resources/SandboxRuntime"), withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("resources/SandboxRuntime/mcp_relay.py"))
    try FileManager.default.createDirectory(at: root.appendingPathComponent("home/Library/Developer"), withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("home/.gitconfig"))
    try FileManager.default.createDirectory(at: root.appendingPathComponent("codex-home"), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: root.appendingPathComponent("codex"))
    return root
}

private func helperFixture() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // Minimal 64-bit Mach-O header: little-endian magic then CPU_TYPE_ARM64.
    var binary = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01]); binary.append(Data(repeating: 0, count: 24))
    let executable = directory.appendingPathComponent("nono")
    try binary.write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let lock: [String: String] = ["version": "0.81.0", "platform": "aarch64-apple-darwin", "binary_sha256": sha256(binary),
                                  "identifier": "ai.nolabs.nono", "team_identifier": "54DFBSV5GX"]
    try JSONSerialization.data(withJSONObject: lock).write(to: directory.appendingPathComponent("runtime.lock.json"))
    return directory
}

private func helperFromFixture() throws -> ExternalSandboxHelper {
    let directory = try helperFixture()
    return try ExternalSandboxHelper.verified(executable: directory.appendingPathComponent("nono"), lock: directory.appendingPathComponent("runtime.lock.json"), checkSignature: false)
}

private func sha256(_ data: Data) -> String {
    let process = Process(), output = Pipe(), input = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum"); process.arguments = ["-a", "256"]
    process.standardInput = input; process.standardOutput = output
    try! process.run()
    input.fileHandleForWriting.write(data); try! input.fileHandleForWriting.close()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return String(text.split(separator: " ")[0])
}

@Test(.tags(.critical)) func helperVerificationRejectsChecksumAndArchitectureMismatches() throws {
    let directory = try helperFixture()
    defer { try? FileManager.default.removeItem(at: directory) }
    let helper = try ExternalSandboxHelper.verified(executable: directory.appendingPathComponent("nono"), lock: directory.appendingPathComponent("runtime.lock.json"), checkSignature: false)
    #expect(helper.version == "0.81.0" && helper.executable.lastPathComponent == "nono")
    // The real signature check runs against the fixture bytes and must fail: unsigned data is never a verified helper.
    #expect(throws: ExternalSandboxHelper.Failure.self) { try ExternalSandboxHelper.verified(executable: directory.appendingPathComponent("nono"), lock: directory.appendingPathComponent("runtime.lock.json")) }
    try Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01] + [UInt8](repeating: 0, count: 24)).write(to: directory.appendingPathComponent("nono"))
    #expect(throws: ExternalSandboxHelper.Failure.checksum) { try ExternalSandboxHelper.verified(executable: directory.appendingPathComponent("nono"), lock: directory.appendingPathComponent("runtime.lock.json"), checkSignature: false) }
    var lock = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("runtime.lock.json"))) as! [String: String]
    lock["binary_sha256"] = sha256(try Data(contentsOf: directory.appendingPathComponent("nono")))
    try JSONSerialization.data(withJSONObject: lock).write(to: directory.appendingPathComponent("runtime.lock.json"))
    #expect(throws: ExternalSandboxHelper.Failure.architecture) { try ExternalSandboxHelper.verified(executable: directory.appendingPathComponent("nono"), lock: directory.appendingPathComponent("runtime.lock.json"), checkSignature: false) }
    #expect(throws: ExternalSandboxHelper.Failure.self) { try ExternalSandboxHelper.verified(executable: directory.appendingPathComponent("missing/nono"), lock: directory.appendingPathComponent("runtime.lock.json"), checkSignature: false) }
}

@Test(.tags(.critical)) func plannerCompilesRoleAndProjectIntoCanonicalGrantsWithoutCwd() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["swift", "apple-signing", "github"]
    var profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    profile.filesystem = .project(extraRoots: [.init(path: root.appendingPathComponent("home/Library/Developer").path, writable: false)])
    let input = ExternalSandboxPlanner.Input(project: project.path + "/", profile: profile, providerHome: root.appendingPathComponent("codex-home"),
                                             providerExecutable: root.appendingPathComponent("codex"), resources: root.appendingPathComponent("resources"),
                                             workerID: "abcd1234", home: root.appendingPathComponent("home"))
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    let canonicalProject = URL(fileURLWithPath: project.path).resolvingSymlinksInPath().path
    #expect(plan.project == canonicalProject && !plan.readOnlyProject)
    let arguments = plan.arguments(helper: helper)
    #expect(arguments.prefix(2) == [helper.executable.path, "run"])
    #expect(!arguments.contains("--allow-cwd"))
    #expect(arguments.contains("--allow") && arguments[arguments.firstIndex(of: "--allow")! + 1] == canonicalProject)
    // Preset folders that exist become session grants; missing ones are skipped; the project is never granted twice.
    let developerFolder = root.appendingPathComponent("home/Library/Developer").resolvingSymlinksInPath().path
    #expect(plan.grants.contains(.init(.allow, developerFolder)))
    #expect(plan.grants.filter { $0.path == canonicalProject }.count == 1)
    #expect(!plan.grants.contains { $0.path.hasSuffix("/.bun") })
    // The policy file lives in the worker folder, outside every grant; only its tmp subfolder and socket are granted.
    #expect(!plan.grants.contains { plan.policyFile.path.hasPrefix($0.path + "/") })
    #expect(plan.grants.contains(.init(.allow, plan.temporary.path)) && plan.grants.contains(.init(.unixSocket, plan.socket.path)))
    #expect(plan.grants.contains(.init(.readFile, root.appendingPathComponent("home/.gitconfig").resolvingSymlinksInPath().path)))
    #expect(plan.grants.contains(.init(.allow, root.appendingPathComponent("home/Library/Caches/Switchboard").resolvingSymlinksInPath().path)))
    // Mediated commands follow the ticked presets: signing and GitHub get the Keychain, git keeps its helper trees; git's own
    // sandbox has neither Keychain nor network, only its network route does (`narrowedGitSplitsKeychainFromLocalWork`).
    let names = plan.commands.map(\.name).sorted()
    #expect(names.contains("codesign") && names.contains("security") && names.contains("git"))
    let git = plan.commands.first { $0.name == "git" }!
    #expect(!git.keychain && !git.network && git.executableTrees.contains("/bin"))
    #expect(git.routes.contains { $0.sandbox.keychain && $0.sandbox.network && $0.sandbox.executableTrees.contains("/bin") })
    let document = plan.policyDocument()
    let policies = (document["command_policies"] as! [String: Any])["commands"] as! [String: Any]
    #expect((policies["codesign"] as! [String: Any])["allow_direct_exec_bypass"] as? [String] == ["/usr/bin/codesign"])
    #expect((policies["security"] as! [String: Any])["allow_direct_exec_bypass"] == nil)
    #expect((policies["git"] as! [String: Any])["allow_direct_exec_bypass"] == nil)
    // `security` carries an argument allow-list, so its sandbox moves into the session edge with nono's invocation policy:
    // signing alone lists identities only, never a secret.
    let securityPolicy = policies["security"] as! [String: Any]
    #expect(securityPolicy["sandbox"] == nil && securityPolicy["executable"] as? String == "/usr/bin/security")
    let edge = (securityPolicy["from"] as! [String: Any])["session"] as! [String: Any]
    let security = edge["sandbox"] as! [String: Any]
    #expect(security["keychain_access"] as? String == "read" && (security["fs_write"] as! [String]).contains(canonicalProject))
    #expect((security["fs_read_file"] as! [String]).contains { $0.hasSuffix("/.gitconfig") })
    #expect((security["network"] as! [String: Bool])["allow_all"] == false)
    let invocation = edge["invocation_policy"] as! [String: Any]
    #expect(invocation["default"] as? String == "deny" && invocation["deny"] == nil && invocation["approve"] == nil)
    let allow = invocation["allow"] as! [[String: [String: [String]]]]
    #expect(allow == [["argv": ["prefix": ["find-identity"]]]])
    // Commands without an allow-list keep the shorthand and filter no arguments.
    #expect((policies["codesign"] as! [String: Any])["sandbox"] != nil && (policies["codesign"] as! [String: Any])["from"] == nil)
    #expect((policies["git"] as! [String: Any])["sandbox"] == nil && (policies["git"] as! [String: Any])["from"] != nil)
    #expect(plan.commands.first { $0.name == "security" }?.arguments == [.prefix(["find-identity"])])
    #expect(plan.commands.filter { !["security", "gh"].contains($0.name) }.allSatisfy { $0.arguments == nil })
    #expect(plan.authority.contains { $0.hasPrefix("command security ") && $0.hasSuffix("argv=prefix \"find-identity\"") })
    #expect((document["workdir"] as! [String: String])["access"] == "none")
    #expect(plan.environment["TMPDIR"] == plan.temporary.path && plan.environment["SWITCHBOARD_EXTERNAL_SANDBOX"] == "1")
    #expect(plan.environment["SSL_CERT_FILE"] == "/etc/ssl/cert.pem")
}

@Test(.tags(.critical)) func plannerKeepsReadersReadOnlyAndRefusesUnsupportedRoles() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    func input(_ profile: AgentPermissionProfile) -> ExternalSandboxPlanner.Input {
        .init(project: project.path, profile: profile, providerHome: root.appendingPathComponent("codex-home"), providerExecutable: root.appendingPathComponent("codex"),
              resources: root.appendingPathComponent("resources"), workerID: "r", home: root.appendingPathComponent("home"))
    }
    let reader = try ExternalSandboxPlanner.plan(input(AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project)), helper: .success(helper)).get()
    let canonicalProject = URL(fileURLWithPath: project.path).resolvingSymlinksInPath().path
    #expect(reader.readOnlyProject && reader.grants.contains(.init(.read, canonicalProject)))
    #expect(reader.grants.contains(.init(.allow, canonicalProject + "/research")) && reader.commands.isEmpty)
    #expect(ExternalSandboxPlanner.plan(input(.unrestricted), helper: .success(helper)) == .failure(.unrestricted))
    #expect(ExternalSandboxPlanner.plan(input(AgentRoleCatalog.preset(AgentRoleID.editor).profile(for: project)), helper: .success(helper)) == .failure(.networkOff))
    var off = project; off.commandSandbox = false
    #expect(ExternalSandboxPlanner.plan(input(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: off)), helper: .success(helper)) == .failure(.commandSandboxOff))
    #expect(ExternalSandboxPlanner.plan(input(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)), helper: .failure(.checksum)) == .failure(.helper(.checksum)))
    var noRelay = input(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)); noRelay.resources = root
    #expect(ExternalSandboxPlanner.plan(noRelay, helper: .success(helper)) == .failure(.resourcesMissing))
}

@Test(.tags(.critical)) func launchWrapsTheProviderInOneProcessGroupAndRewritesAppServersToTheRelay() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    let input = ExternalSandboxPlanner.Input(project: project.path, profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project),
                                             providerHome: root.appendingPathComponent("codex-home"), providerExecutable: root.appendingPathComponent("codex"),
                                             resources: root.appendingPathComponent("resources"), workerID: "w1", home: root.appendingPathComponent("home"))
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    let launch = ExternalSandboxLaunch(plan: plan, helper: helper)
    let command = launch.command(provider: root.appendingPathComponent("codex"), arguments: ["app-server", "--listen", "stdio://"])
    #expect(command.executable.path == "/usr/bin/python3" && command.arguments.contains { $0.contains("os.setsid()") })
    let separator = command.arguments.lastIndex(of: "--")!
    #expect(Array(command.arguments[(separator + 1)...]) == ExternalSandboxLaunch.providerEnvironmentReset + [root.appendingPathComponent("codex").path, "app-server", "--listen", "stdio://"])
    #expect(plan.environment["XDG_CONFIG_HOME"] == ExternalSandboxLocations.config.path && plan.environment["XDG_STATE_HOME"] == ExternalSandboxLocations.state.path)
    #expect(command.arguments[separator - 2 ..< separator].first.map { ["--allow", "--read", "--read-file", "--allow-unix-socket"].contains($0) } == true)
    let relay = plan.relayCommand(for: "switchboard_browser")
    #expect(relay.command == "/usr/bin/python3" && relay.arguments == ["-I", plan.relay.path, plan.socket.path, "switchboard_browser"])
    #expect(plan.socket.path.utf8.count <= 104)
    // Thread and turn parameters under the boundary: nothing is asked; the engine reports the external sandbox.
    let profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    #expect(profile.codexThreadParameters(external: true)["approvalPolicy"] == .string("never"))
    #expect(profile.codexThreadParameters(external: false)["approvalPolicy"] == .string("on-request"))
    let turn = profile.codexTurnParameters(projectPath: project.path, external: true)
    #expect(turn["approvalPolicy"] == .string("never") && turn["sandboxPolicy"]?["type"] == .string("externalSandbox"))
    #expect(turn["sandboxPolicy"]?["networkAccess"] == .string("enabled"))
    #expect(profile.codexTurnParameters(projectPath: project.path)["sandboxPolicy"]?["type"] == .string("workspaceWrite"))
}

@Test func relayRewriteKeepsProjectServersInsideAndWritesTheHostSpec() async throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    var input = ExternalSandboxPlanner.Input(project: project.path, profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project),
                                             providerHome: root.appendingPathComponent("codex-home"), providerExecutable: root.appendingPathComponent("codex"),
                                             resources: root.appendingPathComponent("resources"), workerID: "w2", home: root.appendingPathComponent("home"))
    input.sandboxRoot = root.appendingPathComponent("sandbox")
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    try plan.materialize()
    defer { plan.removeWorkerFolder() }
    #expect(FileManager.default.fileExists(atPath: plan.policyFile.path))
    let config: JSONValue = .object([
        "mcp_servers.switchboard_browser": .object(["command": .string("/usr/bin/python3"), "args": .array([.string("-I"), .string("/app/server.py")]),
                                                    "enabled": .bool(true), "required": .bool(true), "env": .object(["LANG": .string("ru")])]),
        "mcp_servers.switchboard_user_chrome": .object(["command": .string("/usr/bin/false"), "args": .array([]), "enabled": .bool(false), "required": .bool(false)]),
        "mcp_servers.project_tool": .object(["command": .string("/usr/bin/python3"), "args": .array([]), "enabled": .bool(true)]),
        "web_search": .string("disabled")
    ])
    let client = CodexClient(transport: CodexConnection())
    let rewritten = try await client.relayedForTesting(config, boundary: ExternalSandboxLaunch(plan: plan, helper: helper))
    let browser = rewritten["mcp_servers.switchboard_browser"]
    #expect(browser["command"] == .string("/usr/bin/python3") && browser["args"].array.map(\.string) == ["-I", plan.relay.path, plan.socket.path, "switchboard_browser"])
    #expect(browser["env"] == .null && browser["required"] == .bool(true))
    #expect(rewritten["mcp_servers.switchboard_user_chrome"]["command"] == .string("/usr/bin/false"))
    #expect(rewritten["mcp_servers.project_tool"]["args"] == .array([]) && rewritten["web_search"] == .string("disabled"))
    let spec = try JSONSerialization.jsonObject(with: Data(contentsOf: plan.serversFile)) as! [String: Any]
    let servers = spec["servers"] as! [String: Any]
    #expect(servers.count == 1)
    let entry = servers["switchboard_browser"] as! [String: Any]
    #expect(entry["command"] as? String == "/usr/bin/python3" && entry["args"] as? [String] == ["-I", "/app/server.py"])
    #expect((entry["env"] as? [String: String])?["LANG"] == "ru")
    #expect(entry["cwd"] as? String == plan.project)
}

@Test func plannerGrantsTheFoldersForEveryProjectToCodex() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let shared = root.appendingPathComponent("self-projects"), notes = root.appendingPathComponent("notes")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    let project = Project(path: root.appendingPathComponent("project").path)
    let profile = AgentRoleCatalog.preset(AgentRoleID.developer)
        .profile(for: project, sharedRoots: [.init(path: shared.path, writable: true), .init(path: notes.path, writable: false)])
    let input = ExternalSandboxPlanner.Input(project: project.path, profile: profile, providerHome: root.appendingPathComponent("codex-home"),
                                             providerExecutable: root.appendingPathComponent("codex"), resources: root.appendingPathComponent("resources"),
                                             workerID: "share123", home: root.appendingPathComponent("home"))
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    #expect(plan.grants.contains(.init(.allow, shared.resolvingSymlinksInPath().path)))
    #expect(plan.grants.contains(.init(.read, notes.resolvingSymlinksInPath().path)))
    // The Codex turn's own writable roots carry the writable shared folder too.
    let policy = try #require(profile.codexTurnParameters(projectPath: project.path)["sandboxPolicy"])
    #expect(policy["writableRoots"].array.contains(.string(shared.path)) && !policy["writableRoots"].array.contains(.string(notes.path)))
}

private extension CodexIntegration {
    static func boundaryInput(project: String, profile: AgentPermissionProfile, root: URL, inbox: URL) -> ExternalSandboxPlanner.Input {
        boundaryInput(project: project, permissions: profile, home: root.appendingPathComponent("codex-home"), executable: root.appendingPathComponent("codex"),
                      resources: root.appendingPathComponent("resources"), workflowDirectories: [], inbox: inbox)
    }
}

private func claudeInput(_ root: URL, project: Project, workerID: String) -> ExternalSandboxPlanner.Input {
    var input = ExternalSandboxPlanner.Input(project: project.path, profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project),
                                             providerHome: root.appendingPathComponent("codex-home"), providerExecutable: root.appendingPathComponent("codex"),
                                             resources: root.appendingPathComponent("resources"), workerID: workerID, home: root.appendingPathComponent("home"))
    input.settingsFile = true; input.mediateProcessList = true; input.commandInventory = true
    return input
}

@Test func plannerOmitsCommandPoliciesWithoutMediatedCommands() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    let input = ExternalSandboxPlanner.Input(project: project.path, profile: AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project),
                                             providerHome: root.appendingPathComponent("codex-home"), providerExecutable: root.appendingPathComponent("codex"),
                                             resources: root.appendingPathComponent("resources"), workerID: "noexec", home: root.appendingPathComponent("home"))
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    // nono 0.81.0 refuses `executable_dirs` without a mediated command (B1 probe): the whole section is left out.
    #expect(plan.commands.isEmpty && plan.policyDocument()["command_policies"] == nil)
    // A plan with a mediated command keeps it.
    var developer = input; developer.profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project); developer.mediateProcessList = true
    let mediated = try ExternalSandboxPlanner.plan(developer, helper: .success(helper)).get()
    #expect(mediated.policyDocument()["command_policies"] != nil)
}

@Test func claudePlanGrantsSettingsFileInboxAndMediatesPgrepWithStableAuthority() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    let inbox = root.appendingPathComponent("inbox"), attachments = root.appendingPathComponent("dropped")
    for folder in [inbox, attachments] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    var input = claudeInput(root, project: project, workerID: "c1")
    input.extraWrites = [inbox.path]; input.extraReads = [attachments.path, root.appendingPathComponent("missing").path]
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    #expect(plan.grants.contains(.init(.readFile, plan.settingsFile.path)))
    #expect(plan.grants.contains(.init(.allow, inbox.resolvingSymlinksInPath().path)))
    #expect(plan.grants.contains(.init(.read, attachments.resolvingSymlinksInPath().path)))
    #expect(!plan.grants.contains { $0.path.hasSuffix("/missing") })
    #expect(plan.grants.contains(.init(.allow, root.appendingPathComponent("codex-home").resolvingSymlinksInPath().path)))
    let pgrep = try #require(plan.commands.first { $0.name == "pgrep" })
    #expect(pgrep.executable == "/usr/bin/pgrep" && !pgrep.keychain && !pgrep.network)
    // The settings file is outside every writable grant.
    #expect(!plan.grants.contains { $0.mode == .allow && plan.settingsFile.path.hasPrefix($0.path + "/") })
    // Equal rights give equal authority whatever the worker; a changed setting changes it.
    var same = claudeInput(root, project: project, workerID: "c2"); same.extraWrites = [inbox.path]; same.extraReads = [attachments.path]
    let other = try ExternalSandboxPlanner.plan(same, helper: .success(helper)).get()
    #expect(other.authority == plan.authority && other.worker != plan.worker)
    #expect(!plan.authority.contains { $0.contains(plan.worker.path) })
    var narrower = claudeInput(root, project: project, workerID: "c3"); narrower.extraReads = [attachments.path]
    #expect(try ExternalSandboxPlanner.plan(narrower, helper: .success(helper)).get().authority != plan.authority)
    // A bare input adds neither: pgrep and the settings file are planner inputs, not defaults.
    let codex = try ExternalSandboxPlanner.plan(.init(project: project.path, profile: input.profile, providerHome: input.providerHome,
                                                      providerExecutable: input.providerExecutable, resources: input.resources, workerID: "x1", home: input.home),
                                                helper: .success(helper)).get()
    #expect(!codex.commands.contains { $0.name == "pgrep" } && !codex.grants.contains { $0.path == codex.settingsFile.path })
}

/// The Switchboard project's own trusted commands once `/usr/bin/log show` and `zsh scripts/request-app-restart.sh` are
/// replaced by the app-owned `app_log` and `request_app_restart`: the Claude inventory accepts the rest. Only
/// `log show` makes the project ineligible; the restart script still plans but cannot reach the app from inside.
@Test func switchboardProjectPassesTheInventoryWithoutLogShowAndTheRestartScript() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let remaining = ["ps", "sysctl -n", "gh", "git push", "git pull", "git fetch", "git clone", "git ls-remote", "git worktree",
                     "swift build", "swift test", "swift run", "swift package", "xcodebuild", "codesign",
                     "zsh scripts/build-app.sh", "zsh scripts/test.sh"]
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["github", "swift", "apple-signing"]
    project.sandboxCommands = remaining
    let trusted = try #require(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project).commandSandbox?.unsandboxed)
    #expect(Set(remaining).isSubset(of: Set(trusted)))
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "sb1"), helper: .success(helper)).get()
    #expect(plan.commands.contains { $0.name == "codesign" } && plan.commands.contains { $0.name == "pgrep" })
    // Also without any mediated command (gh or git not installed): none of them is an unrunnable head or names a path.
    #expect(ExternalSandboxPlanner.unrunnableTrustedCommand(trusted, mediated: [], grants: plan.grants, home: root.appendingPathComponent("home")) == nil)
    for removed in ["/usr/bin/log show", "zsh scripts/request-app-restart.sh"] {
        project.sandboxCommands = remaining + [removed]
        let result = ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "sb2"), helper: .success(helper))
        if removed.hasPrefix("/usr/bin/log") { #expect(result == .failure(.trustedCommandOutside(removed))) }
        else { #expect((try? result.get()) != nil, "a project script runs inside the boundary; only the restart it requests needs the app") }
    }
}

@Test func codexBoundaryGrantsAndExportsTheSettingsProposalInbox() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    let shared = root.appendingPathComponent("inbox", isDirectory: true)
    let inbox = try #require(SettingsProposalInbox.chatFolder("codex-worker-a", directory: shared, create: true))
    let sibling = try #require(SettingsProposalInbox.chatFolder("codex-worker-b", directory: shared, create: true))
    var input = CodexIntegration.boundaryInput(project: project.path, profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project),
                                               root: root, inbox: inbox)
    input.workerID = "cx1"; input.home = root.appendingPathComponent("home")
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    #expect(plan.grants.contains(.init(.allow, inbox.resolvingSymlinksInPath().path)))
    // Only the worker's own folder: neither the whole inbox nor another chat's folder is granted.
    #expect(!plan.grants.contains { $0.path == shared.resolvingSymlinksInPath().path || $0.path == sibling.resolvingSymlinksInPath().path })
    // Codex has the inbox and mediated pgrep, as Claude; no settings file (Claude-only launch settings).
    #expect(plan.commands.contains { $0.name == "pgrep" } && !plan.grants.contains { $0.path == plan.settingsFile.path })
    let environment = CodexConnection.boundaryEnvironment(ExternalSandboxLaunch(plan: plan, helper: helper, settingsInbox: inbox))
    #expect(environment[SettingsProposalInbox.environmentKey] == inbox.path)
    #expect(environment["TMPDIR"] == plan.temporary.path && environment["SWITCHBOARD_EXTERNAL_SANDBOX"] == "1")
    // Negative: a launch without a folder exports no variable.
    #expect(CodexConnection.boundaryEnvironment(ExternalSandboxLaunch(plan: plan, helper: helper))[SettingsProposalInbox.environmentKey] == nil)
    // PATH: Claude's base list first, then the other inherited entries once each, order kept; relative entries dropped.
    let path = CodexConnection.boundaryEnvironment(ExternalSandboxLaunch(plan: plan, helper: helper),
                                                   inheritedPath: "/usr/bin:/Users/x/.local/bin:/bin:relative:/opt/homebrew/bin:/Users/x/.local/bin::/opt/tools")["PATH"]
    #expect(path == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/Users/x/.local/bin:/opt/tools")
    #expect(CodexConnection.boundaryEnvironment(ExternalSandboxLaunch(plan: plan, helper: helper), inheritedPath: nil)["PATH"]
            == "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    // Commands under the boundary run in a non-login shell, so path_helper cannot move nono's shims behind /usr/bin.
    let arguments = CodexConnection.boundaryArguments(ExternalSandboxLaunch(plan: plan, helper: helper))
    #expect(arguments == ["-c", "allow_login_shell=false"])
    // Negative: the native launch gets no extra argument.
    #expect(CodexConnection.boundaryArguments(nil).isEmpty)
    // Negative: without the inbox input no grant appears for it.
    var bare = input; bare.extraWrites = []; bare.workerID = "cx2"
    let barePlan = try ExternalSandboxPlanner.plan(bare, helper: .success(helper)).get()
    #expect(!barePlan.grants.contains { $0.path.hasPrefix(shared.resolvingSymlinksInPath().path) })
}

@Test(.tags(.critical)) func commandInventoryRefusesTrustedCommandsTheBoundaryCannotRun() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let home = root.appendingPathComponent("home")
    let projectPath = root.appendingPathComponent("project").resolvingSymlinksInPath().path
    let grants: [ExternalSandboxPlan.Grant] = [.init(.allow, projectPath), .init(.unixSocket, "/private/tmp/x.sock")]
    func check(_ trusted: [String], mediated: Set<String> = []) -> String? {
        ExternalSandboxPlanner.unrunnableTrustedCommand(trusted, mediated: mediated, grants: grants, home: home)
    }
    // The app's base entries never make a project ineligible, although `ps` cannot run under nono.
    #expect(check(AccessPresetCatalog.baseUnsandboxed) == nil)
    #expect(check(["zsh scripts/test.sh", "zsh scripts/build-app.sh", "swift build", "xcodebuild"]) == nil)
    #expect(check(["gh", "git push"], mediated: ["gh", "git"]) == nil)
    #expect(check(["python3 \(projectPath)/tools/x.py", "cat /dev/null", "/usr/bin/env true"]) == nil)
    // Negative: unrunnable heads (also by absolute path), unmediated Keychain tools, paths outside every grant.
    #expect(check(["/usr/bin/log show --last 1m"]) == "/usr/bin/log show --last 1m")
    #expect(check(["launchctl load x.plist"]) == "launchctl load x.plist")
    #expect(check(["security find-identity"]) == "security find-identity")
    #expect(check(["security find-identity"], mediated: ["security"]) == nil)
    #expect(check(["cp job.plist ~/Library/LaunchAgents/"]) == "cp job.plist ~/Library/LaunchAgents/")
    #expect(check(["cat '/private/var/root/x'"]) == "cat '/private/var/root/x'")
    #expect(check(["tee /private/tmp/x.sock"]) == "tee /private/tmp/x.sock")
    #expect(check(["osascript -e x"]) == "osascript -e x" && check(["pkill -f x"]) == "pkill -f x" && check(["sudo true"]) == "sudo true")
    // In the planner: Claude refuses the boundary with the command named; an input without the inventory still plans.
    var project = Project(path: root.appendingPathComponent("project").path)
    project.sandboxCommands = ["zsh scripts/test.sh", "/usr/bin/log show"]
    let input = claudeInput(root, project: project, workerID: "inv1")
    #expect(ExternalSandboxPlanner.plan(input, helper: .success(helper)) == .failure(.trustedCommandOutside("/usr/bin/log show")))
    var bare = input; bare.commandInventory = false
    #expect((try? ExternalSandboxPlanner.plan(bare, helper: .success(helper)).get()) != nil)
    let reason = ExternalSandboxPlanner.Ineligible.trustedCommandOutside("/usr/bin/log show")
    #expect(reason.description(language: .english).contains("`/usr/bin/log show`") && reason.description(language: .russian).contains("`/usr/bin/log show`"))
}

/// Codex goes through the same planner path as Claude: the inventory refuses an unrunnable trusted command, the base
/// entries stay exempt, `pgrep` is mediated, and role-defined reasons win over the helper check.
@Test func codexAppliesTheCommandInventoryThroughTheSamePlannerPath() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    func decision(_ commands: [String], role: String = AgentRoleID.developer,
                  helper result: Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>? = nil) -> Result<ExternalSandboxLaunch, ExternalSandboxPlanner.Ineligible> {
        project.sandboxCommands = commands
        var input = CodexIntegration.boundaryInput(project: project.path, profile: AgentRoleCatalog.preset(role).profile(for: project),
                                                   root: root, inbox: root.appendingPathComponent("inbox"))
        input.workerID = "cxi"; input.home = root.appendingPathComponent("home")
        return CodexIntegration.boundaryDecision(input, helper: { result ?? .success(helper) })
    }
    // An unrunnable trusted command: native sandbox, the command named.
    guard case .failure(.trustedCommandOutside("/usr/bin/log show")) = decision(["zsh scripts/test.sh", "/usr/bin/log show"]) else {
        Issue.record("Codex must refuse the boundary for an unrunnable trusted command"); return
    }
    // Without it: under the boundary, with mediated pgrep.
    let plan = try decision(["zsh scripts/test.sh"]).get().plan
    #expect(plan.commands.contains { $0.name == "pgrep" && $0.executable == "/usr/bin/pgrep" && !$0.keychain && !$0.network })
    // The base entries `ps` and `sysctl -n` are exempt although `ps` cannot run under nono.
    let trusted = try #require(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project).commandSandbox?.unsandboxed)
    #expect(Set(AccessPresetCatalog.baseUnsandboxed).isSubset(of: Set(trusted)) && AccessPresetCatalog.baseUnsandboxed.contains("ps"))
    #expect((try? decision(["ps", "sysctl -n"]).get()) != nil)
    // Negative: `ps` with an argument is not the base entry; other unrunnable heads are refused too.
    guard case .failure(.trustedCommandOutside("ps aux")) = decision(["ps aux"]),
          case .failure(.trustedCommandOutside("launchctl list")) = decision(["launchctl list"]) else {
        Issue.record("Only the exact base entries are exempt"); return
    }
    // A role-defined reason comes before the helper: an Operator chat is never reported as a missing helper.
    guard case .failure(.unrestricted) = decision(["/usr/bin/log show"], role: AgentRoleID.fullOperator, helper: .failure(.missing("/x/nono"))) else {
        Issue.record("Operator falls back as unrestricted"); return
    }
    guard case .failure(.helper(.missing("/x/nono"))) = decision([], helper: .failure(.missing("/x/nono"))) else {
        Issue.record("A Developer chat without a verified helper falls back with the helper reason"); return
    }
}

/// The Codex fallback notice: once per chat and reason, RU/EN with the route, nothing for role-defined reasons.
@Test func codexFallbackNoticeIsShownOncePerSessionAndReason() {
    var notices = CodexBoundaryNotices()
    let chat = AgentSessionReference(connection: .originalCodex, nativeID: "a"), other = AgentSessionReference(connection: .originalCodex, nativeID: "b")
    let outside = ExternalSandboxPlanner.Ineligible.trustedCommandOutside("/usr/bin/log show")
    let first = notices.note(outside, session: chat)
    #expect(first == CodexBoundaryNotices.text(outside))
    #expect(notices.note(outside, session: chat) == nil)
    // Another chat gets its own notice; another reason in the same chat is shown.
    #expect(notices.note(outside, session: other) != nil)
    #expect(notices.note(.helper(.checksum), session: chat) != nil)
    // A worker under the boundary resets the chat, so a later fallback is shown again.
    #expect(notices.note(nil, session: chat) == nil && notices.note(outside, session: chat) != nil)
    // Role-defined reasons are only logged.
    for reason in [ExternalSandboxPlanner.Ineligible.unrestricted, .networkOff, .commandSandboxOff] {
        #expect(notices.note(reason, session: AgentSessionReference(connection: .originalCodex, nativeID: "r")) == nil)
    }
    // The text names the command, the route and the sandbox, in both languages, from the same source as Claude's notice.
    let english = CodexBoundaryNotices.text(outside, language: .english), russian = CodexBoundaryNotices.text(outside, language: .russian)
    #expect(english.hasPrefix("External boundary unavailable:") && english.contains("`/usr/bin/log show`")
            && english.contains("remove it from the project settings") && english.contains("the Codex sandbox and approval prompts"))
    #expect(russian.hasPrefix("Внешняя граница недоступна:") && russian.contains("`/usr/bin/log show`")
            && russian.contains("убери её из настроек проекта") && russian.contains("песочницей Codex"))
}

/// The name a mediated command matches, shared by the inventory and the settings proposal review.
@Test func commandHeadIsTheExecutableNameOfATrustedCommand() {
    #expect(ExternalSandboxPlanner.commandHead("/usr/bin/security find-identity") == "security")
    #expect(ExternalSandboxPlanner.commandHead("  'codesign' --sign X") == "codesign")
    #expect(ExternalSandboxPlanner.commandHead("scripts/transcribe-audio") == "transcribe-audio")
    // Negative: nothing to run has no head.
    #expect(ExternalSandboxPlanner.commandHead(" \t ") == nil && ExternalSandboxPlanner.commandHead("") == nil)
}

/// Apple's `/usr/bin/git` is an `xcrun` shim that cannot start inside a mediated sandbox; the planner mediates the real binary.
@Test func mediatedGitIsTheRealBinaryNotTheXcrunShim() throws {
    let real = "/bin/sh"
    #expect(ExternalSandboxPlanner.resolveGit(found: "/usr/bin/git", homebrew: nil, locate: { _ in real }) == real)
    // Negative: another git stays as found; a missing or non-executable answer keeps the shim rather than inventing a path.
    #expect(ExternalSandboxPlanner.resolveGit(found: "/opt/homebrew/bin/git", locate: { _ in real }) == "/opt/homebrew/bin/git")
    #expect(ExternalSandboxPlanner.resolveGit(found: "/usr/bin/git", homebrew: nil, locate: { _ in nil }) == "/usr/bin/git")
    #expect(ExternalSandboxPlanner.resolveGit(found: "/usr/bin/git", homebrew: nil, locate: { _ in "/nonexistent/git" }) == "/usr/bin/git")
    #expect(ExternalSandboxPlanner.resolveGit(found: nil, locate: { _ in real }) == nil)
    #expect(ExternalSandboxPlanner.resolveGit(found: "/usr/bin/git", homebrew: real, locate: { _ in nil }) == real)
}

@Test func resolveGitIsLazyAndInvalidatesCacheWhenSymlinkRetargets() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let gitV1 = root.appendingPathComponent("git-v1")
    let gitV2 = root.appendingPathComponent("git-v2")
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: gitV1)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: gitV2)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gitV1.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gitV2.path)

    let link = root.appendingPathComponent("git-link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: gitV1)

    // 1. Lazy locate: when homebrew is executable, locate("git") is never invoked.
    var locateCalls = 0
    let direct = ExternalSandboxPlanner.resolveGit(found: "/usr/bin/git", homebrew: link.path, locate: { _ in
        locateCalls += 1
        return gitV2.path
    })
    #expect(direct == link.path)
    #expect(locateCalls == 0)

    // 2. Cached resolveGitCached reuses located result while symlink & target are unchanged,
    //    and invalidates immediately when the symlink is retargeted to a different binary.
    ExternalSandboxPlanner.resetGitResolveCacheForTesting()
    let missingHomebrew = root.appendingPathComponent("no-homebrew-git").path
    var locatedTarget = link.path
    var cachedLocateCalls = 0
    let first = ExternalSandboxPlanner.resolveGitCached(found: "/usr/bin/git", homebrew: missingHomebrew, locate: { _ in
        cachedLocateCalls += 1
        return locatedTarget
    })
    let second = ExternalSandboxPlanner.resolveGitCached(found: "/usr/bin/git", homebrew: missingHomebrew, locate: { _ in
        cachedLocateCalls += 1
        return locatedTarget
    })
    #expect(first == link.path && second == link.path)
    #expect(cachedLocateCalls == 1)

    // Negative test: retarget symlink from git-v1 -> git-v2 after cache; cache must invalidate and re-invoke locate.
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: gitV2)
    locatedTarget = gitV2.path
    let third = ExternalSandboxPlanner.resolveGitCached(found: "/usr/bin/git", homebrew: missingHomebrew, locate: { _ in
        cachedLocateCalls += 1
        return locatedTarget
    })
    #expect(third == gitV2.path)
    #expect(cachedLocateCalls == 2)

    // Negative test: homebrew symlink retargeted to broken/missing target invalidates cache and falls back to locate.
    let hbLink = root.appendingPathComponent("hb-git")
    try FileManager.default.createSymbolicLink(at: hbLink, withDestinationURL: gitV1)
    let hb1 = ExternalSandboxPlanner.resolveGitCached(found: "/usr/bin/git", homebrew: hbLink.path, locate: { _ in
        cachedLocateCalls += 1
        return gitV2.path
    })
    #expect(hb1 == hbLink.path)
    #expect(cachedLocateCalls == 2)
    try FileManager.default.removeItem(at: hbLink)
    let hb2 = ExternalSandboxPlanner.resolveGitCached(found: "/usr/bin/git", homebrew: hbLink.path, locate: { _ in
        cachedLocateCalls += 1
        return gitV2.path
    })
    #expect(hb2 == gitV2.path)
    #expect(cachedLocateCalls == 3)
    ExternalSandboxPlanner.resetGitResolveCacheForTesting()
}

// MARK: - Named Keychain items (user decision 2026-11-12)

@Test func keychainItemRuleAcceptsExactNamesOnlyAndBuildsTheExactReadForms() throws {
    typealias Item = AgentPermissionProfile.KeychainItem
    #expect(try KeychainItemRule.checked(.init(service: "  my api ", account: " ")).get() == Item(service: "my api"))
    #expect(try KeychainItemRule.checked(.init(service: "svc.v2_x-y@host:443/p+q=", account: "me@example.com")).get().account == "me@example.com")
    #expect(try KeychainItemRule.checked(.init(service: "Ключ")).get().service == "Ключ")
    // Negative: empty, too long, wildcards, quotes, backslash, control characters, a leading dash, reserved services.
    #expect(KeychainItemRule.checked(.init(service: "   ")) == .failure(.empty))
    #expect(KeychainItemRule.checked(.init(service: String(repeating: "a", count: 129))) == .failure(.tooLong))
    #expect(KeychainItemRule.checked(.init(service: "ok", account: String(repeating: "a", count: 129))) == .failure(.tooLong))
    for bad in ["api*", "a?b", "a\"b", "a'b", "a\\b", "a\tb", "a\nb", "a\u{0}b", "-w", "-s", "a;b", "a|b", "$(x)", "a`b`"] {
        #expect(KeychainItemRule.checked(.init(service: bad)) == .failure(.characters), "\(bad.debugDescription)")
        #expect(KeychainItemRule.checked(.init(service: "ok", account: bad)) == .failure(.characters), "\(bad.debugDescription)")
    }
    for reserved in ["Claude Code-credentials", "claude code-credentials-1a2b3c4d", "Chrome Safe Storage", "CHROMIUM SAFE STORAGE", "Claude Safe Storage", "Switchboard.APNs.v1", "switchboard.apns"] {
        #expect(KeychainItemRule.checked(.init(service: reserved)) == .failure(.reserved))
    }
    // Exact forms only: both orders without an account, every order of the three groups with one.
    let plain = KeychainItemRule.argumentForms(.init(service: "my api"))
    #expect(plain == [["find-generic-password", "-s", "my api", "-w"], ["find-generic-password", "-w", "-s", "my api"]])
    let withAccount = KeychainItemRule.argumentForms(.init(service: "svc", account: "me"))
    #expect(withAccount.count == 6 && Set(withAccount).count == 6)
    #expect(withAccount.allSatisfy { $0.first == "find-generic-password" && $0.count == 6 && !$0.contains("-g") })
    #expect(withAccount.contains(["find-generic-password", "-a", "me", "-s", "svc", "-w"]) && withAccount.contains(["find-generic-password", "-w", "-s", "svc", "-a", "me"]))
    // Usable: invalid dropped, duplicates merged, capped.
    let many = (1...20).map { Item(service: "s\($0)") } + [.init(service: "s1"), .init(service: "bad*")]
    #expect(KeychainItemRule.usable(many).count == KeychainItemRule.maximumPerProject)
    #expect(KeychainItemRule.usable([.init(service: " a "), .init(service: "a"), .init(service: "Chrome Safe Storage")]) == [.init(service: "a")])
}

@Test func plannerMediatesSecurityWithExactItemReadsAndChangesAuthorityWithTheList() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = []
    func plan(_ project: Project, role: String = AgentRoleID.developer, worker: String = "k") throws -> ExternalSandboxPlan {
        var input = claudeInput(root, project: project, workerID: worker)
        input.profile = AgentRoleCatalog.preset(role).profile(for: project)
        return try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    }
    // No signing, no items: no `security` at all.
    #expect(try plan(project).commands.contains { $0.name == "security" } == false)
    // Items alone: `security` is mediated with only their exact reads; no identity listing.
    project.keychainItems = [.init(service: "openai-api"), .init(service: "deepgram", account: "me"), .init(service: "bad*")]
    let items = try plan(project)
    let security = try #require(items.commands.first { $0.name == "security" })
    #expect(security.executable == "/usr/bin/security" && security.keychain && !security.network)
    let rules = try #require(security.arguments)
    #expect(rules.count == 8 && !rules.contains(.prefix(["find-identity"])))
    #expect(rules.contains(.exact(["find-generic-password", "-s", "openai-api", "-w"])))
    #expect(!rules.contains { if case .exact(let argv) = $0 { return argv.contains("bad*") }; return true })
    let commands = (items.policyDocument()["command_policies"] as! [String: Any])["commands"] as! [String: Any]
    let edge = ((commands["security"] as! [String: Any])["from"] as! [String: Any])["session"] as! [String: Any]
    let invocation = edge["invocation_policy"] as! [String: Any]
    #expect(invocation["default"] as? String == "deny")
    #expect((invocation["allow"] as! [[String: [String: [String]]]]).first == ["argv": ["exact": ["find-generic-password", "-s", "openai-api", "-w"]]])
    // Signing and items: one command, rules unioned.
    project.accessPresets = ["apple-signing"]
    let both = try #require(try plan(project).commands.first { $0.name == "security" }?.arguments)
    #expect(both.first == .prefix(["find-identity"]) && both.count == 9)
    // Launch identity: the same list keeps the authority, another list replaces it.
    let same = try plan(project, worker: "k2")
    #expect(try plan(project, worker: "k3").authority == same.authority)
    var fewer = project; fewer.keychainItems = [.init(service: "openai-api")]
    #expect(try plan(fewer).authority != same.authority)
    #expect(same.authority.contains { $0.contains("\"openai-api\"") })
    // Reader and Editor never get items: no shell sandbox, so no `security`.
    project.accessPresets = []
    for role in [AgentRoleID.reader, AgentRoleID.editor] {
        #expect(AgentRoleCatalog.preset(role).profile(for: project).commandSandbox?.keychainItems == nil)
    }
    #expect(try plan(project, role: AgentRoleID.reader).commands.contains { $0.name == "security" } == false)
    // The command sandbox switch off removes them too.
    var off = project; off.commandSandbox = false
    #expect(AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: off).commandSandbox == nil)
}

// MARK: - Narrowed mediated git and gh (user decision 2026-11-13)

/// Which sandbox nono gives an argv, with nono 0.81.0's matcher semantics (whole tokens; `prefix` from the first argument;
/// `contains` a contiguous run; deny before allow before default; the first matching intercept wins). The semantics were
/// checked with `nono why` (`narrowedGitPolicyIsAcceptedByThePinnedHelper` repeats that when the helper is present).
private enum Selection: Equatable { case refused(String), denied, route(Int), own }
private func matches(_ rule: ExternalSandboxCommand.ArgumentRule, _ argv: [String]) -> Bool {
    switch rule {
    case .exact(let tokens): return argv == tokens
    case .prefix(let tokens): return argv.starts(with: tokens)
    case .contains(let tokens):
        guard !tokens.isEmpty, tokens.count <= argv.count else { return false }
        return (0...(argv.count - tokens.count)).contains { Array(argv[$0..<$0 + tokens.count]) == tokens }
    }
}
private func select(_ command: ExternalSandboxCommand, _ argv: [String]) -> Selection {
    if let refusal = command.refusals.first(where: { matches($0.rule, argv) }) { return .refused(refusal.reason) }
    if let allowed = command.arguments, !allowed.contains(where: { matches($0, argv) }) { return .denied }
    if let index = command.routes.firstIndex(where: { $0.rules.contains { matches($0, argv) } }) { return .route(index) }
    return .own
}

private let gitFixture = ExternalSandboxPlanner.gitCommand("/opt/homebrew/bin/git", trees: ["/bin", "/opt/homebrew/libexec/git-core"],
                                                           home: "/Users/u", roots: ["/x", "/shared"])

@Test func narrowedGitSplitsKeychainFromLocalWork() throws {
    let git = gitFixture
    // Its own sandbox: no Keychain, no network, local protocols only, the identity and index variables a commit needs.
    #expect(!git.keychain && !git.network && git.arguments == nil)
    #expect(git.sandbox.environment == ExternalSandboxPlanner.gitLocalEnvironment)
    #expect(git.sandbox.setEnvironment == ["GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "file", "HOME": "/Users/u",
                                           "GIT_PAGER": "cat", "PAGER": "cat"])
    #expect(git.sandbox.executableFiles == ["/usr/bin/false", "/usr/bin/true"] && git.sandbox.prependArguments.isEmpty)
    for name in ["GIT_AUTHOR_NAME", "GIT_COMMITTER_EMAIL", "GIT_AUTHOR_DATE", "GIT_INDEX_FILE", "GIT_DIR", "GIT_WORK_TREE", "GIT_EDITOR", "GIT_SEQUENCE_EDITOR"] {
        #expect(git.sandbox.environment!.contains(name))
    }
    let keychain = git.routes[0].sandbox, clone = git.routes[1].sandbox
    #expect(keychain.keychain && keychain.network && keychain.executableTrees == git.executableTrees && keychain.executableFiles.isEmpty)
    #expect(keychain.environment == ExternalSandboxPlanner.plainEnvironment)
    #expect(keychain.setEnvironment == ["GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "https", "HOME": "/Users/u",
                                        "GIT_EDITOR": ":", "GIT_SEQUENCE_EDITOR": ":", "GIT_PAGER": "cat", "PAGER": "cat"])
    #expect(keychain.prependArguments == ExternalSandboxPlanner.gitKeychainPrepend(helper: "osxkeychain"))
    let prepend = keychain.prependArguments
    #expect(prepend.first == "--no-pager" && prepend.contains("core.hooksPath=/dev/null") && prepend.contains("core.fsmonitor=false") && prepend.contains("core.askPass="))
    // The helper list is reset, then one helper is added for github.com only: no helper answers for another host.
    #expect(prepend.firstIndex(of: "credential.helper=")! < prepend.firstIndex(of: "credential.https://github.com.helper=osxkeychain")!)
    #expect(prepend.filter { $0.contains("helper=") } == ["credential.helper=", "credential.https://github.com.helper=osxkeychain"])
    #expect(!clone.keychain && clone.network && clone.setEnvironment["GIT_ALLOW_PROTOCOL"] == "https:file"
            && clone.setEnvironment["GIT_PAGER"] == "cat" && clone.setEnvironment["PAGER"] == "cat"
            && clone.prependArguments.isEmpty)
    // Never passed from the caller, in any git sandbox: config injection, replaced config files, programs git would run.
    let forbidden = ["GIT_*", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0",
                     "GIT_CONFIG_VALUE_0", "GIT_CONFIG_PARAMETERS", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_ASKPASS", "SSH_ASKPASS",
                     "GIT_PROXY_COMMAND", "GIT_EXTERNAL_DIFF", "GIT_PAGER", "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR", "XDG_CONFIG_HOME"]
    for sandbox in [git.sandbox, keychain, clone] {
        #expect(Set(sandbox.environment ?? ["GIT_*"]).isDisjoint(with: forbidden))
        // The user's global config stays the one git reads: neither replaced nor switched off.
        #expect(sandbox.setEnvironment["GIT_CONFIG_GLOBAL"] == nil && sandbox.setEnvironment["GIT_CONFIG_NOSYSTEM"] == nil && sandbox.setEnvironment["HOME"] == "/Users/u")
    }
}

@Test(.tags(.critical)) func mediatedGitRunsApplesSignedCredentialHelperOnlyWithTheKeychain() {
    // Any existing executable stands in for Apple's helper; the first one present wins, git's own name is the fallback.
    #expect(ExternalSandboxPlanner.gitCredentialHelper(candidates: ["/nonexistent/helper", "/usr/bin/true"]) == "/usr/bin/true")
    #expect(ExternalSandboxPlanner.gitCredentialHelper(candidates: ["/nonexistent/helper"]) == "osxkeychain")
    let helper = "/Library/Developer/CommandLineTools/usr/libexec/git-core/git-credential-osxkeychain"
    let git = ExternalSandboxPlanner.gitCommand("/opt/homebrew/bin/git", trees: ["/bin"], home: "/Users/u", roots: ["/x"], credentialHelper: helper)
    let keychain = git.routes[0].sandbox
    #expect(keychain.prependArguments.filter { $0.contains("helper=") } == ["credential.helper=", "credential.https://github.com.helper=" + helper])
    #expect(keychain.executableFiles == [helper])
    #expect(!git.sandbox.executableFiles.contains(helper) && git.routes[1].sandbox.executableFiles == git.sandbox.executableFiles)
}

@Test(.tags(.critical)) func narrowedGitGivesTheKeychainOnlyToTheAcceptedShapes() {
    let git = gitFixture
    let keychain: [[String]] = [
        ["push"], ["push", "--dry-run", "origin", "HEAD"], ["fetch"], ["fetch", "origin"], ["ls-remote", "--refs", "origin", "x"],
        ["ls-remote", "--exit-code", "origin", "HEAD"],
        // The verification queue's own calls (`verification_snapshot.publish_plan`, `reconcile_publication`).
        ["-C", "/x", "push", "--force-with-lease=refs/heads/main:abc", "origin", "h:refs/heads/main"],
        ["-C", "/x", "ls-remote", "--refs", "origin", "refs/heads/main"], ["-C", "/shared", "fetch"]]
    for argv in keychain { #expect(select(git, argv) == .route(0), "\(argv)") }
    // Negative: local work, aliases, injected config and every other global option stay in the sandbox without Keychain.
    let local: [[String]] = [
        ["status"], ["commit", "-m", "x"], ["commit", "-m", "push"], ["rebase", "--continue"], ["-c", "alias.x=!sh", "x"],
        ["-c", "alias.x=!sh", "x", "push"], ["x", "push"], ["-c", "credential.helper=osxkeychain", "push"], ["-c", "credential.https://example.com.helper=osxkeychain", "push"], ["-C", "/x", "-c", "a=b", "push"],
        ["--config-env=a=B", "push"], ["--git-dir=/y/.git", "push"], ["--work-tree", "/y", "push"], ["--exec-path=/tmp", "push"],
        ["-C", "/other", "push"], ["-C", "/x/", "push"], ["-C", "/x", "-C", "y", "push"], ["--no-pager", "push"], ["-P", "fetch"],
        ["credential-osxkeychain", "get"], ["-C", "/other", "credential", "fill"], ["worktree", "add", "--detach", "/x/w", "HEAD"],
        ["commit-tree", "t", "-p", "b"], ["update-ref", "refs/x", "h"], ["remote", "update"], ["submodule", "update"], ["Push"]]
    for argv in local { #expect(select(git, argv) == .own, "\(argv)") }
    #expect(select(git, ["clone", "https://example.invalid/r"]) == .route(1))
    #expect(select(git, ["-C", "/x", "clone", "u"]) == .route(1))
    #expect(select(git, ["-c", "a=b", "clone", "u"]) == .own)
    for argv in [["pull"], ["pull", "--rebase"], ["-C", "/x", "pull"], ["-C", "/shared", "pull", "origin"]] {
        #expect(select(git, argv) == .refused(ExternalSandboxPlanner.gitPullRefusal), "\(argv)")
    }
    for argv in [["credential", "fill"], ["credential", "approve"], ["-C", "/x", "credential", "fill"]] {
        #expect(select(git, argv) == .refused(ExternalSandboxPlanner.gitCredentialRefusal), "\(argv)")
    }
}

@Test func mediatedGitRefusesHashObjectStdinAndKeepsFileOperands() {
    let git = gitFixture
    let refused = [
        ["hash-object", "-w", "--stdin"], ["hash-object", "--stdin", "-w"],
        ["hash-object", "--stdin-paths"], ["hash-object", "-w", "--stdin-paths"],
        ["-C", "/x", "hash-object", "-w", "--stdin"], ["-C", "/shared", "hash-object", "--stdin"],
        ["-C", "/x", "hash-object", "--stdin-paths"],
    ]
    for argv in refused {
        #expect(select(git, argv) == .refused(ExternalSandboxPlanner.gitHashStdinRefusal), "\(argv)")
    }
    let pathspecRefused = [
        ["add", "--pathspec-from-file=-"],
        ["checkout", "--pathspec-from-file", "-"],
        ["-C", "/x", "restore", "--staged", "--pathspec-from-file=-"],
    ]
    for argv in pathspecRefused {
        #expect(select(git, argv) == .refused(ExternalSandboxPlanner.gitPathspecStdinRefusal), "\(argv)")
    }
    let allowed = [
        ["hash-object", "-w", "payload.txt"], ["hash-object", "-w", "--path", "payload.txt", "copy.txt"],
        ["hash-object", "-w", "--", "--stdin"], ["update-ref", "--stdin"],
        ["add", "--", "hash-object", "--stdin"],
        ["add", "--pathspec-from-file=/tmp/paths.txt"],
        ["commit", "-m", "fix --pathspec-from-file=-"],
    ]
    for argv in allowed {
        #expect(select(git, argv) == .own, "\(argv)")
    }
}

@Test func agentZshRefusesPatchFromPipeOnlyUnderTheBoundary() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sb-zdot-git-\(UUID().uuidString)", isDirectory: true)
    let bin = root.appendingPathComponent("bin", isDirectory: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try AgentZshEnvironment.materialize(in: root)
    let fakeGit = bin.appendingPathComponent("git")
    try "#!\(fixturePython)\nprint('ran')\n".write(to: fakeGit, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: fakeGit)

    func run(_ script: String, boundary: Bool = true) throws -> (Int32, String) {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", script]
        process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "HOME": root.path, "ZDOTDIR": root.path,
                               "SWITCHBOARD_EXTERNAL_SANDBOX": boundary ? "1" : "0"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    for arguments in ["am", "am --3way", "-C '/any path/w' am --3way", "-c a=b --no-pager apply --index", "apply -", "apply --cached -",
                      "apply -p 1", "am --"] {
        let (status, output) = try run("print x | git \(arguments)")
        #expect(status == 126 && output == AgentZshEnvironment.gitPatchPipeRefusal, "\(arguments): \(status) \(output)")
    }
    for arguments in ["am --3way /tmp/a.patch", "apply -p 1 a.patch", "apply -- a.patch", "am --continue", "-C /w am --abort",
                      "commit -F -", "log apply", "-C am status", "-C"] {
        let (status, output) = try run("print x | git \(arguments)")
        #expect(status == 0 && output == "ran", "\(arguments): \(status) \(output)")
    }
    #expect(try run("git am") == (0, "ran"))
    #expect(try run("git apply < \(fakeGit.path)") == (0, "ran"))
    #expect(try run("print x | git am", boundary: false) == (0, "ran"))
}

@Test(.tags(.critical)) func agentZshEnvironmentEnablesNullGlobPipeFailNoBgNice() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sb-zdot-\(UUID().uuidString)", isDirectory: true)
    let zdot = root.appendingPathComponent("agent-zdot", isDirectory: true)
    let userZdot = root.appendingPathComponent("user-zdot", isDirectory: true)
    try FileManager.default.createDirectory(at: userZdot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try "export SWITCHBOARD_USER_ZSHENV_RELAYED=yes\nsetopt NOMATCH\n".write(
        to: userZdot.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8
    )
    try AgentZshEnvironment.materialize(in: zdot)
    let env = AgentZshEnvironment.environment(inherited: ["ZDOTDIR": userZdot.path], directory: zdot)
    #expect(env["ZDOTDIR"] == zdot.path)
    #expect(env[AgentZshEnvironment.userZdotdirKey] == userZdot.path)

    func runZsh(_ script: String) throws -> (Int32, String) {
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", script]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path].merging(env) { _, new in new }
        process.standardOutput = out
        process.standardError = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    let (optsStatus, optsOut) = try runZsh("print -r -- \"$SWITCHBOARD_USER_ZSHENV_RELAYED|$options[nullglob]|$options[pipefail]|$options[bgnice]\"")
    #expect(optsStatus == 0 && optsOut == "yes|on|on|off", "unexpected zsh options: \(optsOut)")

    let (globStatus, globOut) = try runZsh("echo /nonexistent-switchboard-glob-check-*")
    #expect(globStatus == 0 && globOut.isEmpty, "unmatched glob should succeed with empty output: status=\(globStatus) out=\(globOut)")

    let (pipeStatus, _) = try runZsh("false | tail -n 1")
    #expect(pipeStatus != 0, "PIPE_FAIL must propagate non-zero exit status from failing pipeline stage")

    // Verify ExternalSandboxPlan grants agentZdot read-only (never writable) and exports ZDOTDIR.
    let fixture = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let plan = try ExternalSandboxPlanner.plan(claudeInput(fixture, project: Project(path: fixture.appendingPathComponent("project").path), workerID: "z1"),
                                               helper: .success(try helperFromFixture())).get()
    #expect(plan.environment["ZDOTDIR"] == AgentZshEnvironment.directory.path)
    #expect(plan.grants.contains(.init(.read, AgentZshEnvironment.directory.path)))
    #expect(!plan.grants.contains(.init(.allow, AgentZshEnvironment.directory.path)))
}

@Test func narrowedGitCompilesToABaseEdgeAndKeychainIntercepts() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["github"]
    let input = claudeInput(root, project: project, workerID: "g1")
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    guard let git = plan.commands.first(where: { $0.name == "git" }) else { return }   // no git on this Mac: nothing to compile
    // The project root is the accepted `-C` path, canonical.
    #expect(git.routes[0].rules.contains(.prefix(["-C", plan.project, "push"])))
    #expect(git.routes[0].sandbox.setEnvironment["HOME"] == root.appendingPathComponent("home").resolvingSymlinksInPath().path)
    let policy = ((plan.policyDocument()["command_policies"] as! [String: Any])["commands"] as! [String: Any])["git"] as! [String: Any]
    #expect(policy["sandbox"] == nil)
    let edge = (policy["from"] as! [String: Any])["session"] as! [String: Any]
    let base = edge["sandbox"] as! [String: Any]
    #expect(base["keychain_access"] == nil && (base["network"] as! [String: Bool])["allow_all"] == false && base["argv_prepend"] == nil)
    let environment = base["environment"] as! [String: Any]
    #expect(!(environment["allow_vars"] as! [String]).contains("GIT_*"))
    #expect((environment["set_vars"] as! [String: String])["GIT_ALLOW_PROTOCOL"] == "file")
    #expect((base["unsafe_macos_seatbelt_rules"] as! [String]).contains("(allow process-exec* (literal \"/usr/bin/true\"))"))
    let invocation = edge["invocation_policy"] as! [String: Any]
    #expect(invocation["default"] as? String == "allow" && invocation["allow"] == nil)
    #expect((invocation["deny"] as! [[String: Any]]).contains { ($0["argv"] as? [String: [String]]) == ["prefix": ["pull"]] && $0["reason"] as? String == ExternalSandboxPlanner.gitPullRefusal })
    let intercept = policy["intercept"] as! [[String: Any]]
    #expect(intercept.count == git.routes.map(\.rules.count).reduce(0, +))
    let first = intercept[0]
    #expect((first["match"] as! [String: Any])["argv"] as? [String: [String]] == ["prefix": ["push"]])
    #expect(first["action"] as? [String: String] == ["type": "passthrough"])
    let sandbox = first["sandbox"] as! [String: Any]
    #expect(sandbox["keychain_access"] as? String == "read" && (sandbox["network"] as! [String: Bool])["allow_all"] == true)
    #expect(sandbox["argv_prepend"] as? [String] == ExternalSandboxPlanner.gitKeychainPrepend(helper: ExternalSandboxPlanner.gitCredentialHelper()))
    #expect((sandbox["fs_write"] as! [String]) == (base["fs_write"] as! [String]))
    #expect(((sandbox["environment"] as! [String: Any])["set_vars"] as! [String: String])["GIT_ALLOW_PROTOCOL"] == "https")
    let clone = intercept.first { ($0["match"] as! [String: Any])["argv"] as? [String: [String]] == ["prefix": ["clone"]] }!["sandbox"] as! [String: Any]
    #expect(clone["keychain_access"] == nil && (clone["network"] as! [String: Bool])["allow_all"] == true)
}

@Test(.tags(.critical)) func narrowedGhRefusesTokensExtensionsAndAliases() {
    let gh = ExternalSandboxPlanner.ghCommand("/opt/homebrew/bin/gh", home: "/Users/u")
    #expect(gh.keychain && gh.network && gh.routes.isEmpty)
    #expect(gh.sandbox.environment == ExternalSandboxPlanner.plainEnvironment)
    #expect(gh.sandbox.setEnvironment == ["HOME": "/Users/u", "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_PAGER": "cat", "GIT_TERMINAL_PROMPT": "0"])
    for name in ["GH_HOST", "GH_CONFIG_DIR", "GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GH_*", "GIT_*", "PAGER", "EDITOR", "BROWSER"] {
        #expect(!gh.sandbox.environment!.contains(name))
    }
    for argv in [["pr", "list"], ["pr", "view", "1", "--json", "title"], ["api", "repos/a/b"], ["run", "list"], ["repo", "view"],
                 ["issue", "list"], ["release", "list"], ["auth", "status"], ["auth", "status", "--active"], ["--version"]] {
        #expect(select(gh, argv) == .own, "\(argv)")
    }
    for argv in [["auth", "token"], ["auth", "status", "--show-token"], ["auth", "git-credential", "get"], ["extension", "install", "x"],
                 ["ext", "list"], ["extensions"], ["alias", "set", "x", "!sh"], ["config", "set", "editor", "x"], ["pr", "list", "--show-token"]] {
        #expect(select(gh, argv) == .refused(ExternalSandboxPlanner.ghRefusal), "\(argv)")
    }
    // Default deny: other auth forms, config reads, extensions and aliases run by name, codespaces.
    for argv in [["auth", "status", "-t"], ["auth", "login"], ["auth", "setup-git"], ["auth", "refresh"], ["config", "get", "editor"],
                 ["my-extension"], ["x"], ["codespace", "ssh"], ["gist", "create", "f"], []] {
        #expect(select(gh, argv) == .denied, "\(argv)")
    }
}

/// gh's login record reaches gh's own sandbox only, and only while it holds no plain-text token (user decision 2026-11-13).
@Test func ghLoginRecordIsReadableOnlyWithoutAPlainToken() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("gh-login-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let folder = home.appendingPathComponent(".config/gh", isDirectory: true)
    #expect(ExternalSandboxPlanner.ghLoginReads(home: home).isEmpty)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let canonical = folder.resolvingSymlinksInPath().path
    #expect(ExternalSandboxPlanner.ghLoginReads(home: home) == [canonical])   // no hosts.yml yet: nothing secret to hide
    let hosts = folder.appendingPathComponent("hosts.yml")
    try "github.com:\n    users:\n        DPostnik:\n    git_protocol: https\n    user: DPostnik\n".write(to: hosts, atomically: true, encoding: .utf8)
    #expect(ExternalSandboxPlanner.ghLoginReads(home: home) == [canonical])
    try "github.com:\n    oauth_token: \"\"\n    user: DPostnik\n".write(to: hosts, atomically: true, encoding: .utf8)
    #expect(ExternalSandboxPlanner.ghLoginReads(home: home) == [canonical])
    for text in ["github.com:\n    oauth_token: gho_secret\n    user: DPostnik\n",
                 "github.com:\n    users:\n        DPostnik:\n            oauth_token: gho_secret\n"] {
        try text.write(to: hosts, atomically: true, encoding: .utf8)
        #expect(ExternalSandboxPlanner.ghLoginReads(home: home).isEmpty, "\(text)")
    }
    // A linked folder is not followed.
    try FileManager.default.removeItem(at: folder)
    let elsewhere = home.appendingPathComponent("elsewhere", isDirectory: true)
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
    #expect(ExternalSandboxPlanner.ghLoginReads(home: home).isEmpty)
}

/// gh may start the mediated git (its edge equals the agent's own), reads its login record in its own sandbox only, and its
/// sandbox may run `/usr/bin/security` by path (go-keyring), which nono's child exec gate would otherwise refuse.
@Test func ghChainsGitAndReadsItsLoginRecordInItsOwnSandboxOnly() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let login = root.appendingPathComponent("home/.config/gh", isDirectory: true)
    try FileManager.default.createDirectory(at: login, withIntermediateDirectories: true)
    try "github.com:\n    user: DPostnik\n".write(to: login.appendingPathComponent("hosts.yml"), atomically: true, encoding: .utf8)
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["github", "apple-signing"]
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "gc"), helper: .success(helper)).get()
    guard let gh = plan.commands.first(where: { $0.name == "gh" }) else { return }   // no gh on this Mac
    let folder = login.resolvingSymlinksInPath().path
    #expect(gh.sandbox.reads == [folder])
    // No session grant inside the user's home covers the login record (grants of the test's own temp tree are not the home).
    let home = root.appendingPathComponent("home").resolvingSymlinksInPath().path
    #expect(!plan.grants.contains { $0.path == folder || $0.path.hasPrefix(folder + "/") || ($0.path.hasPrefix(home) && folder.hasPrefix($0.path + "/")) })
    let commands = (plan.policyDocument()["command_policies"] as! [String: Any])["commands"] as! [String: Any]
    func edge(_ name: String, _ caller: String = "session") -> [String: Any]? {
        ((commands[name] as? [String: Any])?["from"] as? [String: Any])?[caller] as? [String: Any]
    }
    #expect(((edge("gh")!["sandbox"] as! [String: Any])["fs_read"] as! [String]).contains(folder))
    for (name, value) in commands where name != "gh" {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        #expect(!text.contains(".config/gh"), "\(name)")
    }
    #expect(plan.authority.contains { $0.hasPrefix("command gh ") && $0.contains("reads=" + folder) })
    if let git = plan.commands.first(where: { $0.name == "git" }) {
        #expect(gh.canUse == ["git"] && git.callers == ["gh"])
        #expect((commands["gh"] as! [String: Any])["can_use"] as? [String] == ["git"])
        let session = try #require(edge("git")), chained = try #require(edge("git", "gh"))
        #expect(NSDictionary(dictionary: session).isEqual(to: chained))
        #expect((session["sandbox"] as! [String: Any])["keychain_access"] == nil)
    }
    // The keyring lookup: one Seatbelt exec rule for `/usr/bin/security` in gh's own sandbox, no direct-exec bypass anywhere.
    #expect(gh.sandbox.executableFiles == ["/usr/bin/security"])
    let rules = (edge("gh")!["sandbox"] as! [String: Any])["unsafe_macos_seatbelt_rules"] as? [String] ?? []
    #expect(rules.contains("(allow process-exec* (literal \"/usr/bin/security\"))"))
    for (name, value) in commands {
        #expect((value as! [String: Any])["allow_direct_exec_bypass"] == nil || name == "codesign", "\(name)")
        if !["gh", "security"].contains(name) {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            #expect(!text.contains("/usr/bin/security"), "\(name)")
        }
    }
}

@Test func gitNarrowingSwitchRestoresThePreviousPolicyAndKeysTheAuthority() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["github"]
    #expect(ExternalSandboxPlanner.gitNarrowingOffKey == "ExternalBoundaryGitNarrowingOff")
    func plan(_ worker: String, narrow: Bool = true, project: Project) throws -> ExternalSandboxPlan {
        var input = claudeInput(root, project: project, workerID: worker); input.narrowGit = narrow
        return try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    }
    let on = try plan("s1", project: project), off = try plan("s2", narrow: false, project: project)
    guard let legacy = off.commands.first(where: { $0.name == "git" }) else { return }
    // Off: one sandbox with Keychain and network, the caller's `GIT_*`, no argument policy (the policy before 2026-11-13),
    // with pager disabled via `set_vars` so non-interactive git never tries to exec `less`.
    #expect(legacy.keychain && legacy.network && legacy.routes.isEmpty && legacy.refusals.isEmpty && legacy.arguments == nil && legacy.sandbox.environment == nil)
    #expect(legacy.sandbox.setEnvironment == ["GIT_PAGER": "cat", "PAGER": "cat"])
    let policy = ((off.policyDocument()["command_policies"] as! [String: Any])["commands"] as! [String: Any])["git"] as! [String: Any]
    #expect(policy["intercept"] == nil && policy["from"] == nil)
    #expect((((policy["sandbox"] as! [String: Any])["environment"] as! [String: Any])["allow_vars"] as! [String]).contains("GIT_*"))
    if let gh = off.commands.first(where: { $0.name == "gh" }) { #expect(gh.arguments == nil && gh.refusals.isEmpty) }
    // Launch identity: the switch, a route and its prepended config are part of it; equal settings keep it.
    #expect(on.authority != off.authority)
    #expect(try plan("s3", project: project).authority == on.authority)
    #expect(try plan("s4", narrow: false, project: project).authority == off.authority)
    let line = try #require(on.authority.first { $0.hasPrefix("command git ") })
    #expect(line.contains("keychain=false network=false") && line.contains("route[keychain=true network=true") && line.contains("core.hooksPath=/dev/null"))
    #expect(line.contains("deny=prefix \"pull\"") && !line.contains(ExternalSandboxPlanner.gitPullRefusal))
    #expect(!on.authority.contains { $0.contains(on.worker.path) })
    // Another folder adds its `-C` routes, so the authority changes with it.
    let shared = root.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    var wider = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    wider.filesystem = .project(extraRoots: [.init(path: shared.path, writable: true)])
    var input = claudeInput(root, project: project, workerID: "s5"); input.profile = wider
    let widened = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    #expect(widened.authority != on.authority)
    #expect(widened.commands.first { $0.name == "git" }!.routes[0].rules.contains(.prefix(["-C", shared.resolvingSymlinksInPath().path, "fetch"])))
}

/// Codex plans git and gh through the same planner path as Claude (invariant 14).
@Test func codexGetsTheSameNarrowedGitAndGh() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["github"]
    let profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    var codex = CodexIntegration.boundaryInput(project: project.path, profile: profile, root: root, inbox: root.appendingPathComponent("inbox"))
    codex.home = root.appendingPathComponent("home")
    let codexPlan = try ExternalSandboxPlanner.plan(codex, helper: .success(helper)).get()
    let claudePlan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "cx"), helper: .success(helper)).get()
    for name in ["git", "gh"] {
        #expect(codexPlan.commands.first { $0.name == name } == claudePlan.commands.first { $0.name == name })
    }
    #expect(codexPlan.commands.first { $0.name == "git" }.map { !$0.routes.isEmpty } ?? true)
}

private func runPinnedNono(_ executable: String, _ arguments: [String], document: [String: Any], fixture: URL) throws
    -> (code: Int32, stdout: String, stderr: String) {
    let process = Process(), output = Pipe()
    // nono 0.83.0 reads the profile path more than once during `nono why`, so `/dev/stdin` hits EOF on the second read.
    let profileURL = fixture.appendingPathComponent("profile-\(UUID().uuidString).json")
    try JSONSerialization.data(withJSONObject: document).write(to: profileURL, options: .atomic)
    defer { try? FileManager.default.removeItem(at: profileURL) }
    let diagnostics = fixture.appendingPathComponent("nono.stderr")
    try Data().write(to: diagnostics)
    let stderr = try FileHandle(forWritingTo: diagnostics)
    defer { try? stderr.close() }
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments.map { $0 == "/dev/stdin" ? profileURL.path : $0 }
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = stderr
    try process.run()
    let stdout = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, stdout, String(decoding: try Data(contentsOf: diagnostics), as: UTF8.self))
}

private func pinnedNonoWhyStatus(_ result: (code: Int32, stdout: String, stderr: String)) throws -> String {
    try #require(result.code == 0, "nono why exited with \(result.code): \(result.stderr)\n\(result.stdout)")
    let json = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    return try #require(json?["status"] as? String, "nono why returned no JSON status: \(result.stdout)\n\(result.stderr)")
}

/// The emitted document is accepted by the pinned helper and its argument rules behave as the tests above assume. Runs when
/// `.build/nono/nono` exists in this checkout or the main checkout (worktrees); the profile goes on stdin, no file is written.
@Test(.tags(.critical)) func narrowedGitPolicyIsAcceptedByThePinnedHelper() throws {
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [package, package.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()]
        .map { $0.appendingPathComponent(".build/nono/nono").path }
    guard let nono = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["github"]
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "n1"), helper: .success(helper)).get()
    let document = plan.policyDocument()
    let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: document, fixture: root)
    let text = stdout + stderr
    #expect(code == 0 && text.contains("Result: valid"), "\(text)")
    // The keychain grant is seen in the intercepts only, never on git's own edge.
    #expect(text.contains("from.intercept[0].sandbox is granted the login keychain") && !text.contains("'git' from.session is granted the login keychain"))
    func why(_ document: [String: Any], _ name: String, _ argv: [String]) throws -> String {
        try pinnedNonoWhyStatus(runPinnedNono(nono, ["why", "--json", "--profile", "/dev/stdin", "--command", name, "--"] + argv,
                                             document: document, fixture: root))
    }
    guard let git = plan.commands.first(where: { $0.name == "git" }) else { return }
    // Refusals through nono's own invocation policy.
    #expect(try why(document, "git", ["pull"]) == "denied" && why(document, "git", ["credential", "fill"]) == "denied")
    #expect(try why(document, "git", ["push"]) == "allowed" && why(document, "git", ["status"]) == "allowed")
    #expect(try why(document, "git", ["hash-object", "-w", "--stdin"]) == "denied")
    #expect(try why(document, "git", ["hash-object", "--stdin-paths"]) == "denied")
    #expect(try why(document, "git", ["hash-object", "-w", "payload.txt"]) == "allowed")
    #expect(try why(document, "git", ["add", "--pathspec-from-file=-"]) == "denied")
    #expect(try why(document, "git", ["add", "--pathspec-from-file", "-"]) == "denied")
    #expect(try why(document, "git", ["add", "--pathspec-from-file=paths.txt"]) == "allowed")
    // Routing: nono's `why` does not report intercepts, so each route's matchers are replayed as an allow-list (the same
    // matcher shapes) and compared with the selection the other tests assume.
    let commands = (document["command_policies"] as! [String: Any])["commands"] as! [String: Any]
    var mirror = commands["git"] as! [String: Any]
    mirror["intercept"] = nil
    let samples: [[String]] = [["push"], ["-C", plan.project, "push", "--force-with-lease=a:b", "origin", "h:r"], ["ls-remote", "--refs", "origin", "x"],
                               ["status"], ["commit", "-m", "x"], ["rebase", "--continue"], ["-c", "alias.x=!sh", "x"], ["-c", "alias.x=!sh", "x", "push"],
                               ["credential", "fill"], ["-C", "/other", "push"], ["clone", "u"], ["commit", "-m", "push"]]
    for (index, route) in git.routes.enumerated() {
        var edge = (mirror["from"] as! [String: Any])["session"] as! [String: Any]
        edge["invocation_policy"] = ["default": "deny", "allow": route.rules.map { ["argv": $0.matcherForTests] }] as [String: Any]
        mirror["from"] = ["session": edge]
        var replay = document; replay["command_policies"] = ["executable_dirs": [String](), "commands": ["git": mirror]] as [String: Any]
        for argv in samples {
            let expected = select(git, argv)
            let matched = try why(replay, "git", argv) == "allowed"
            if case .refused = expected { continue }
            #expect(matched == (expected == .route(index)), "\(argv) route \(index)")
        }
    }
    if let gh = plan.commands.first(where: { $0.name == "gh" }) {
        for argv in [["auth", "token"], ["auth", "status", "-t"], ["extension", "list"], ["my-extension"], ["pr", "list"], ["auth", "status"]] {
            let expected = select(gh, argv)
            #expect(try why(document, "gh", argv) == (expected == .own ? "allowed" : "denied"), "\(argv)")
        }
        // git started by gh: the same refusals as the agent's own call.
        if gh.canUse.contains("git") {
            func chained(_ argv: [String]) throws -> String {
                try pinnedNonoWhyStatus(runPinnedNono(nono, ["why", "--json", "--profile", "/dev/stdin", "--caller", "gh", "--command", "git", "--"] + argv,
                                                     document: document, fixture: root))
            }
            #expect(try chained(["rev-parse", "--abbrev-ref", "HEAD"]) == "allowed" && chained(["push"]) == "allowed")
            #expect(try chained(["pull"]) == "denied" && chained(["credential", "fill"]) == "denied")
        }
    }
}
private extension ExternalSandboxCommand.ArgumentRule {
    var matcherForTests: [String: [String]] {
        switch self {
        case .exact(let argv): ["exact": argv]
        case .prefix(let argv): ["prefix": argv]
        case .contains(let argv): ["contains": argv]
        }
    }
}

@Test func bothProvidersReadAttachmentsAddedAfterWorkerLaunchWithoutGrantingTheAppHome() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    // Neither store exists when the worker is planned (first-ever screenshot/mobile upload).
    let stores = ["dropped-files", "mobile-photos"].map { root.appendingPathComponent("app-data/" + $0) }
    var codex = CodexIntegration.boundaryInput(project: project.path,
        profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project), root: root,
        inbox: root.appendingPathComponent("inbox"))
    var claude = claudeInput(root, project: project, workerID: "attachment-claude")
    #expect(codex.attachmentDirectories == DroppedFiles.attachmentDirectories)
    #expect(claude.attachmentDirectories == codex.attachmentDirectories)
    codex.attachmentDirectories = stores; claude.attachmentDirectories = stores
    for input in [codex, claude] {
        let before = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
        for store in stores {
            let path = store.resolvingSymlinksInPath().path
            #expect(FileManager.default.fileExists(atPath: path))
            #expect(before.grants.contains(.init(.read, path)))
            #expect(!before.grants.contains { $0.mode == .allow && ($0.path == path || path.hasPrefix($0.path + "/")) })
            // A new attachment is covered by the existing recursive read grant; no worker or scope change is needed.
            let attachment = store.appendingPathComponent("later/screenshot.png")
            try FileManager.default.createDirectory(at: attachment.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: attachment)
        }
        #expect(!before.grants.contains { $0.path == root.appendingPathComponent("app-data").resolvingSymlinksInPath().path })
        #expect(try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get().authority == before.authority)
    }
}

/// The same saved roots compile differently after a resource appears; neither its parent nor siblings are substituted.
@Test func missingExplicitFolderChangesEffectiveAuthorityForBothProvidersWhenCreated() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    // The fixture's provider executable lives directly under root, which is intentionally read-granted.
    // Put the future folder in a separate container so its parent must never become a replacement grant.
    let container = root.appendingPathComponent("destinations")
    let sibling = container.appendingPathComponent("sibling")
    try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
    let missing = container.appendingPathComponent("future-folder")
    let inbox = root.appendingPathComponent("inbox")
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = []
    project.extraRoots = [.init(path: missing.path, writable: true)]
    let profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let inputs = [claudeInput(root, project: project, workerID: "pending-claude"),
                  CodexIntegration.boundaryInput(project: project.path, profile: profile, root: root, inbox: inbox)]
    let before = try inputs.map { try ExternalSandboxPlanner.plan($0, helper: .success(helper)).get() }
    let path = missing.resolvingSymlinksInPath().path
    for plan in before {
        #expect(plan.missingFolders == [path])
        #expect(!plan.grants.contains { $0.path == path || $0.path == container.resolvingSymlinksInPath().path })
        #expect(!plan.grants.contains { $0.mode == .allow && path.hasPrefix($0.path + "/") })
        for language in [AppLanguage.russian, .english] {
            #expect(plan.missingFoldersNotice(language: language)?.contains(path) == true)
        }
        // A moved or deleted folder: the notice also says how to drop the stale grant.
        #expect(plan.missingFoldersNotice(language: .russian)?.contains("Папки для всех проектов") == true)
        #expect(plan.missingFoldersNotice(language: .english)?.contains("Folders for every project") == true)
    }
    #expect(!FileManager.default.fileExists(atPath: missing.path))
    try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
    let after = try inputs.map { try ExternalSandboxPlanner.plan($0, helper: .success(helper)).get() }
    for (old, new) in zip(before, after) {
        #expect(new.missingFolders.isEmpty && new.missingFoldersNotice() == nil)
        #expect(new.grants.contains(.init(.allow, path)))
        #expect(new.authority != old.authority)
        #expect(!new.grants.contains { $0.path == sibling.resolvingSymlinksInPath().path })
        #expect(!new.grants.contains { $0.mode == .allow && path.hasPrefix($0.path + "/") })
    }
    #expect(try inputs.map { try ExternalSandboxPlanner.plan($0, helper: .success(helper)).get().authority } == after.map(\.authority))
    func scope(_ plan: ExternalSandboxPlan) -> CodexIntegration.ChromeScope {
        .init(grant: nil, project: project.path, permissions: profile, route: .direct, scheduled: false,
              chatDirectory: nil, projectSkills: nil, boundaryAuthority: plan.authority, inboxFolder: "original-token")
    }
    // Same settings, different effective authority must replace Codex's worker; unchanged authority must keep it.
    #expect(scope(before[1]) != scope(after[1]))
    let unchanged = try ExternalSandboxPlanner.plan(inputs[1], helper: .success(helper)).get()
    #expect(scope(after[1]) == scope(unchanged))
}

/// The Docker access set opens the daemon socket file only, with nono's `deny_credentials` rule lifted for that file;
/// `~/.docker` itself stays closed, and a saved `~/.docker` folder grant is reported as protected (user decision 2026-11-20).
@Test func dockerSetGrantsOnlyTheSocketAndReportsProtectedFolderGrants() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let home = root.appendingPathComponent("home")
    let socket = home.appendingPathComponent(".docker/run/docker.sock")
    try FileManager.default.createDirectory(at: socket.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: socket)
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["docker"]
    #expect(project.commandSandbox(extraRoots: [])?.unixSockets == ["/var/run/docker.sock", "~/.docker/run/docker.sock"])
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "docker"), helper: .success(helper)).get()
    let path = socket.resolvingSymlinksInPath().path
    let folder = home.appendingPathComponent(".docker").resolvingSymlinksInPath().path
    #expect(plan.grants.contains(.init(.unixSocket, path)) && plan.grants.contains(.init(.bypassProtection, path)))
    #expect(!plan.grants.contains { $0.path == folder || ($0.mode == .bypassProtection && $0.path != path && $0.path.hasPrefix(folder)) })
    #expect(plan.protectedFolders.isEmpty && plan.foldersNotice() == nil)
    let arguments = plan.arguments(helper: helper)
    #expect(zip(arguments, arguments.dropFirst()).contains { $0 == "--bypass-protection" && $1 == path })
    // `~/.docker/config.json` stays denied: Docker clients read an empty config folder inside the worker's temp grant.
    #expect(plan.environment["DOCKER_CONFIG"] == plan.temporary.appendingPathComponent("docker-config").path)
    #expect(plan.environment["DOCKER_CONFIG"]?.hasPrefix(plan.temporary.path + "/") == true)

    // Without the set nothing opens; a saved folder grant of `~/.docker` is named in the chat notice instead.
    project.accessPresets = []
    project.extraRoots = [.init(path: folder, writable: true)]
    let folderOnly = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "docker"), helper: .success(helper)).get()
    #expect(!folderOnly.grants.contains { $0.mode == .unixSocket && $0.path == path || $0.mode == .bypassProtection })
    #expect(folderOnly.protectedFolders == [folder])
    #expect(folderOnly.environment["DOCKER_CONFIG"] == nil)
    for language in [AppLanguage.russian, .english] {
        let text = try #require(folderOnly.foldersNotice(language: language))
        #expect(text.contains(folder) && text.contains("docker"))
        // The banner is app-wide: it names the project whose settings hold the grant.
        #expect(text.hasPrefix(language == .russian ? "Проект «project»." : "Project “project”."))
    }
}

/// Secret env files (user decision 2026-11-21, invariant 12): `.env` and `.env.<suffix>` close at any depth of every granted
/// folder, for the session (nono's `filesystem.deny`) and for every mediated command (which inherits no agent deny); templates
/// stay readable, and writable only where the folder is. Both providers plan the same rules (invariant 14).
@Test(.tags(.critical)) func secretEnvFilesCloseInEveryGrantedFolderForBothProviders() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let shared = root.appendingPathComponent("shared"), reference = root.appendingPathComponent("reference")
    for folder in [shared, reference] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["apple-signing"]
    project.developmentEnvFiles = false
    var profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    profile.filesystem = .project(extraRoots: [.init(path: shared.path, writable: true), .init(path: reference.path, writable: false)])
    var input = claudeInput(root, project: project, workerID: "se1"); input.profile = profile
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    let projectPath = plan.project, sharedPath = shared.resolvingSymlinksInPath().path, referencePath = reference.resolvingSymlinksInPath().path
    #expect(plan.secretFileRoots == [projectPath, sharedPath, referencePath])
    // Provider home, temp folder, toolchains and the app's caches are not user folders: no rule (and no walk) there.
    #expect(!plan.secretFileRoots.contains { $0.hasPrefix(plan.worker.path) || $0.hasSuffix("/codex-home") || $0.hasPrefix("/opt/") || $0.hasSuffix("/Caches/Switchboard") })
    let document = plan.policyDocument()
    // Session denies live in `unsafe_macos_seatbelt_rules` instead of `filesystem.deny` so nono does not walk every root at launch.
    #expect(document["filesystem"] == nil)
    let session = document["unsafe_macos_seatbelt_rules"] as! [String]
    // The fixture's home lies in a granted temporary folder, so the closed sign-in files add their own rules in front.
    let closedFiles = plan.deniedSecretFileRules
    #expect(closedFiles.count == 6 && Array(session.prefix(6)) == closedFiles)
    let envDenies = session.filter { $0.hasPrefix("(deny ") && !closedFiles.contains($0) }
    let sessionDenies = closedFiles + envDenies
    let sessionAllows = session.filter { $0.hasPrefix("(allow ") }
    #expect(envDenies.count == 12)
    #expect(session == sessionDenies + sessionAllows)
    #expect(sessionAllows.allSatisfy { $0.hasPrefix("(allow file-read-data (regex #\"^") || $0.hasPrefix("(allow file-write* (regex #\"^") })
    #expect(sessionAllows.filter { $0.hasPrefix("(allow file-read-data") }.count == 9)
    let writes = sessionAllows.filter { $0.hasPrefix("(allow file-write*") }
    #expect(writes.count == 6 && !writes.contains { $0.contains(referencePath) })
    // The regexes match what nono's globs match: any depth, the folder's own level included, never another folder.
    func pattern(_ rule: String) throws -> NSRegularExpression {
        let start = try #require(rule.range(of: "#\"")), end = try #require(rule.range(of: "\"))", options: .backwards))
        return try NSRegularExpression(pattern: String(rule[start.upperBound..<end.lowerBound]))
    }
    func matches(_ rules: [String], _ path: String) throws -> Bool {
        try rules.contains { try pattern($0).firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil }
    }
    let commands = (document["command_policies"] as! [String: Any])["commands"] as! [String: Any]
    let security = ((commands["security"] as! [String: Any])["from"] as! [String: [String: Any]])["session"]!["sandbox"] as! [String: Any]
    let codesign = (commands["codesign"] as! [String: Any])["sandbox"] as! [String: Any]
    for sandbox in [security, codesign, (commands["pgrep"] as! [String: Any])["sandbox"] as! [String: Any]] {
        let rules = sandbox["unsafe_macos_seatbelt_rules"] as! [String]
        let denies = rules.filter { $0.hasPrefix("(deny ") && !closedFiles.contains($0) }
        #expect(denies.count == 12)
        // Last in the sandbox, denies before the template allows: Seatbelt's last matching rule decides.
        #expect(Array(rules.suffix(session.count)) == session)
        let readDenies = denies.filter { $0.hasPrefix("(deny file-read-data") }
        for path in [projectPath + "/.env", projectPath + "/.env.local", projectPath + "/app/.env", sharedPath + "/a/b/.env.production",
                     referencePath + "/.env.example.bak", projectPath + "/.env.example"] {
            #expect(try matches(readDenies, path), "\(path)")
        }
        for path in [projectPath + "/env", projectPath + "/.envrc", projectPath + "/x.env", projectPath + "/.env/inner", root.path + "/other/.env",
                     projectPath + "x/.env"] {
            #expect(try !matches(readDenies, path), "\(path)")
        }
    }
    let readAllows = sessionAllows.filter { $0.hasPrefix("(allow file-read-data") }
    for path in [projectPath + "/.env.example", projectPath + "/app/web/.env.sample", referencePath + "/.env.template"] {
        #expect(try matches(readAllows, path), "\(path)")
    }
    #expect(try !matches(readAllows, projectPath + "/.env.examples") && !matches(readAllows, projectPath + "/.env"))
    #expect(try matches(writes, projectPath + "/new/.env.example") && !matches(writes, referencePath + "/.env.example"))
    #expect(plan.authority.contains { $0.hasPrefix("secret files **/.env,**/.env.* except .env.example,.env.sample,.env.template in ") })
    // Codex compiles the same folders and rules from the same planner input.
    var codex = CodexIntegration.boundaryInput(project: project.path, profile: profile, root: root, inbox: root.appendingPathComponent("inbox"))
    codex.home = root.appendingPathComponent("home")
    let codexPlan = try ExternalSandboxPlanner.plan(codex, helper: .success(helper)).get()
    #expect(codexPlan.secretFileRoots == plan.secretFileRoots)
    #expect(codexPlan.policyDocument()["filesystem"] as? [String: [String]] == document["filesystem"] as? [String: [String]])
    #expect(codexPlan.policyDocument()["unsafe_macos_seatbelt_rules"] as? [String] == session)
}

/// User decision 2026-11-30: the Developer session reads its own project's development env files. Nothing else opens: no
/// write, no other suffix, no other granted folder, no mediated command, no other role, and nothing when the project is off.
@Test func developerSessionReadsOnlyTheProjectsDevelopmentEnvFiles() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let shared = root.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["apple-signing"]
    project.extraRoots = [.init(path: shared.path, writable: true)]
    func plan(_ project: Project, role: String = AgentRoleID.developer) throws -> ExternalSandboxPlan {
        var input = claudeInput(root, project: project, workerID: "se4")
        input.profile = AgentRoleCatalog.preset(role).profile(for: project)
        return try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    }
    var off = project; off.developmentEnvFiles = false
    let open = try plan(project), closed = try plan(off)
    #expect(open.readsDevelopmentEnv && !closed.readsDevelopmentEnv)
    #expect(open.authority != closed.authority)
    let opened = open.policyDocument(), kept = closed.policyDocument()
    let rules = opened["unsafe_macos_seatbelt_rules"] as! [String], base = kept["unsafe_macos_seatbelt_rules"] as! [String]
    let added = Array(rules.dropFirst(base.count))
    #expect(Array(rules.prefix(base.count)) == base && added == ProjectSecretFiles.developmentRules(project: open.project))
    #expect(added.count == 4 && added.allSatisfy { $0.hasPrefix("(allow file-read-data (regex #\"^") })
    // The deny and every mediated command's policy are the same with the files open and closed.
    #expect(opened["filesystem"] as? [String: [String]] == kept["filesystem"] as? [String: [String]])
    #expect((opened["command_policies"] as! NSDictionary).isEqual(to: kept["command_policies"] as! [String: Any]))
    let patterns = try ProjectSecretFiles.development.map { try NSRegularExpression(pattern: #require(ProjectSecretFiles.regex(open.project, "**/" + $0))) }
    func opens(_ path: String) -> Bool { patterns.contains { $0.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil } }
    for name in [".env", ".env.local", "app/.env", "apps/web/.env.development", ".env.development.local", ".env.test", ".env.test.local"] {
        #expect(opens(open.project + "/" + name), "\(name)")
    }
    for name in [".env.production", ".env.production.local", ".env.staging", ".env.prod", ".env.local.bak", ".env.vault", ".env/inner"] {
        #expect(!opens(open.project + "/" + name), "\(name)")
    }
    #expect(!opens(shared.resolvingSymlinksInPath().path + "/.env") && !opens(open.project + "x/.env"))
    var codex = CodexIntegration.boundaryInput(project: project.path, profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project),
                                               root: root, inbox: root.appendingPathComponent("inbox"))
    codex.home = root.appendingPathComponent("home")
    #expect(try ExternalSandboxPlanner.plan(codex, helper: .success(helper)).get().policyDocument()["unsafe_macos_seatbelt_rules"] as? [String] == rules)
    #expect(try !plan(project, role: AgentRoleID.reader).readsDevelopmentEnv)
    for role in AgentRoleCatalog.presets where role.id != AgentRoleID.developer {
        #expect(role.profile(for: project).effective.developmentEnvFiles == nil, "\(role.id)")
    }
}

@Test func secretEnvFilesKeepTemplatesReadOnlyInAReadOnlyProject() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    var input = claudeInput(root, project: project, workerID: "se2")
    input.profile = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project)
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    #expect(plan.readOnlyProject && plan.secretFileRoots.first == plan.project)
    let rules = plan.policyDocument()["unsafe_macos_seatbelt_rules"] as! [String]
    // The project only reads templates; only a writable folder inside it (the role's scratch folder) may write them.
    let writable = plan.secretFileRoots.filter { plan.grants.contains(.init(.allow, $0)) }
    #expect(!writable.contains(plan.project))
    let writes = rules.filter { $0.hasPrefix("(allow file-write*") }
    #expect(writes.count == writable.count * ProjectSecretFiles.templates.count)
    #expect(writes.allSatisfy { rule in writable.contains { rule.contains(ProjectSecretFiles.regex($0, "**/")!.dropLast(1)) } })
    #expect(ProjectSecretFiles.denyEntries(roots: plan.secretFileRoots) == [plan.project + "/**/.env", plan.project + "/**/.env.*"])
}

@Test func secretEnvFileNamesAndRegexEscaping() {
    for name in [".env", ".env.local", ".env.production", ".env.example.local"] { #expect(ProjectSecretFiles.isSecret(name), "\(name)") }
    for name in [".env.example", ".env.sample", ".env.template", ".envrc", "env", "x.env", ".environment"] { #expect(!ProjectSecretFiles.isSecret(name), "\(name)") }
    #expect(ProjectSecretFiles.regex("/a b/[locale]/x.y+z", "**/.env.*") == #"^/a b/\[locale\]/x\.y\+z/(.*/)?\.env\.[^/]*$"#)
    #expect(ProjectSecretFiles.regex("/q\"x", "**/.env") == #"^/q\"x/(.*/)?\.env$"#)
    #expect(ProjectSecretFiles.regex("/bad\npath", "**/.env") == nil)
    #expect(ProjectSecretFiles.outermost(["/p", "/p/sub", "/q", "/p"]) == ["/p", "/q"])
}

/// The emitted secret-file rules are accepted by the pinned helper and avoid `filesystem.deny` (which triggers nono 0.81.0's
/// unpruned directory walk at every launch). Runtime Seatbelt enforcement is verified by `probe-nono-runtime.py`.
@Test(.tags(.critical)) func secretEnvFilePolicyIsAcceptedByThePinnedHelper() throws {
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [package, package.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()]
        .map { $0.appendingPathComponent(".build/nono/nono").path }
    guard let nono = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let folder = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("app"), withIntermediateDirectories: true)
    for name in [".env", ".env.local", "app/.env", "env.txt", ".env.example"] { try Data("x".utf8).write(to: folder.appendingPathComponent(name)) }
    let project = Project(path: folder.path)
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "se3"), helper: .success(helper)).get()
    let document = plan.policyDocument()
    #expect(document["filesystem"] == nil)
    let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: document, fixture: root)
    let text = stdout + stderr
    #expect(code == 0 && text.contains("Result: valid"), "\(text)")
}

@Test(.tags(.critical)) func processGroupTerminatorKillsDescendantsInSeparateProcessGroup() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("pgt-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let pidFile = dir.appendingPathComponent("grandchild.pid")
    // Parent spawns a grandchild in its own process group (`start_new_session=True`), mirroring Claude's background Bash tasks.
    let script = """
    import os, subprocess, sys, time
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"], start_new_session=True)
    with open(sys.argv[1], "w") as handle:
        handle.write(str(child.pid))
    time.sleep(60)
    """
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", "-c", script, pidFile.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    let parentPID = process.processIdentifier
    var grandchildPID: pid_t = 0
    for _ in 0..<50 {
        if let text = try? String(contentsOf: pidFile, encoding: .utf8), let parsed = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 1 {
            grandchildPID = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(grandchildPID > 1)
    #expect(getpgid(grandchildPID) != getpgid(parentPID))
    ProcessGroupTerminator.terminate(group: parentPID, grace: .milliseconds(200))
    var exited = false
    for _ in 0..<40 {
        let parentDead = !process.isRunning
        let grandchildDead = kill(grandchildPID, 0) != 0 && errno == ESRCH
        if parentDead && grandchildDead { exited = true; break }
        try await Task.sleep(for: .milliseconds(50))
    }
    if !exited {
        kill(grandchildPID, SIGKILL)
        kill(parentPID, SIGKILL)
    }
    #expect(exited)
}

@Test func testProcessesNeverResolveTheSandboxFolderOfTheUser() {
    let temporary = URL(fileURLWithPath: "/tmp/t", isDirectory: true), real = AppIdentity.sandboxDirName
    func root(_ environment: [String: String], isTest: Bool) -> String {
        ExternalSandboxLocations.resolvedRoot(environment: environment, isTestProcess: isTest, temporaryDirectory: temporary).path
    }
    #expect(ExternalSandboxLocations.isRunningUnderTests)
    for isTest in [true, false] { #expect(root(["SWITCHBOARD_DATA_ROOT": "/tmp/x/data"], isTest: isTest) == "/tmp/x/" + real) }
    for environment in [[:], ["SWITCHBOARD_DATA_ROOT": ""]] {
        let isolated = root(environment, isTest: true)
        #expect(isolated.hasPrefix("/tmp/t/switchboard-test-sandbox-\(getpid())-") && isolated.hasSuffix("/" + real))
        #expect(isolated == root(environment, isTest: true))
        #expect(root(environment, isTest: false) == Locations.root.deletingLastPathComponent().appendingPathComponent(real).path)
    }
    #expect(ExternalSandboxLocations.root.path != NSHomeDirectory() + "/Library/Application Support/" + real)
}

@Test func sweepOrphanedWorkersRemovesStaleDeadWorkersAndKeepsFreshOnes() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("sandbox-workers-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)

    let now = Date()
    let staleWorker = root.appendingPathComponent("dead1234", isDirectory: true)
    let freshWorker = root.appendingPathComponent("live5678", isDirectory: true)
    try fm.createDirectory(at: staleWorker, withIntermediateDirectories: true)
    try fm.createDirectory(at: freshWorker, withIntermediateDirectories: true)
    let oldDate = now.addingTimeInterval(-48 * 3600)
    try Data("{}".utf8).write(to: staleWorker.appendingPathComponent("policy.json"))
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleWorker.appendingPathComponent("policy.json").path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleWorker.path)
    try Data("{}".utf8).write(to: freshWorker.appendingPathComponent("policy.json"))

    let removed = ExternalSandboxLocations.sweepOrphanedWorkers(in: root, olderThan: 24 * 3600, now: now, fileManager: fm)
    #expect(removed == 1)
    #expect(!fm.fileExists(atPath: staleWorker.path))
    #expect(fm.fileExists(atPath: freshWorker.path))
}

@Test(.tags(.critical)) func allowedDomainRuleAndNetworkProxyPolicyForEditorAndDeveloper() throws {
    #expect(AllowedDomainRule.usable([" API.Anthropic.com ", "*.googleapis.com", "api.anthropic.com",
                                      "https://example.com", "example.com/path", "example.com:443", "*", "*.*.example.com", "localhost", ""])
            == ["*.googleapis.com", "api.anthropic.com"])
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["github"]
    project.allowedDomains = ["registry.npmjs.org", "github.com"]

    // Editor (network: false) gets ONLY the provider's model API domains, never project.allowedDomains.
    var editorInput = claudeInput(root, project: project, workerID: "net-ed")
    editorInput.profile = AgentRoleCatalog.preset(AgentRoleID.editor).profile(for: project)
    editorInput.modelDomains = ["api.anthropic.com"]
    let editorPlan = try ExternalSandboxPlanner.plan(editorInput, helper: .success(helper)).get()
    #expect(editorPlan.allowedDomains == ["api.anthropic.com"])
    let editorDoc = editorPlan.policyDocument()
    #expect((editorDoc["network"] as? [String: [String]])?["allow_domain"] == ["api.anthropic.com"])
    #expect(editorPlan.authority.contains("network allow api.anthropic.com"))

    // Developer with project.allowedDomains unions modelDomains + projectDomains and pins mediated git Keychain intercept to github.com.
    var devInput = claudeInput(root, project: project, workerID: "net-dev")
    devInput.profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    devInput.modelDomains = ["api.anthropic.com"]
    let devPlan = try ExternalSandboxPlanner.plan(devInput, helper: .success(helper)).get()
    #expect(devPlan.allowedDomains == ["api.anthropic.com", "github.com", "registry.npmjs.org"])
    let devDoc = devPlan.policyDocument()
    #expect((devDoc["network"] as? [String: [String]])?["allow_domain"] == ["api.anthropic.com", "github.com", "registry.npmjs.org"])
    let commands = (devDoc["command_policies"] as? [String: Any])?["commands"] as? [String: Any]
    let gitIntercepts = (commands?["git"] as? [String: Any])?["intercept"] as? [[String: Any]] ?? []
    let pushIntercept = gitIntercepts.first { (($0["match"] as? [String: Any])?["argv"] as? [String: [String]])?["prefix"] == ["push"] }
    let pushNet = (pushIntercept?["sandbox"] as? [String: Any])?["network"] as? [String: Any]
    #expect(pushNet?["allow_domain"] as? [String] == ["github.com"])
    #expect(pushNet?["allow_all"] == nil)

    // Without project.allowedDomains, Developer keeps open outbound network and authority differs (triggers worker replacement).
    var openProject = project; openProject.allowedDomains = nil
    var openInput = claudeInput(root, project: openProject, workerID: "net-open")
    openInput.profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: openProject)
    openInput.modelDomains = ["api.anthropic.com"]
    let openPlan = try ExternalSandboxPlanner.plan(openInput, helper: .success(helper)).get()
    #expect(openPlan.allowedDomains == nil)
    #expect(openPlan.policyDocument()["network"] == nil)
    #expect(openPlan.authority != devPlan.authority)

    // Validate both emitted documents with the pinned nono helper when present.
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [package, package.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()]
        .map { $0.appendingPathComponent(".build/nono/nono").path }
    if let nono = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
        for document in [editorDoc, devDoc] {
            let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: document, fixture: root)
            #expect(code == 0 && (stdout + stderr).contains("Result: valid"), "\(stdout + stderr)")
        }
    }
}

@Test func proxyCredentialsValidateCompileAndPassNono083Validation() throws {
    // Reject reserved Keychain services, non-HTTPS upstreams, reserved env vars, bad formats.
    let valid = AgentPermissionProfile.ProxyCredential(
        name: "Deepgram", upstream: "https://api.deepgram.com/", keychainService: "deepgram-api",
        keychainAccount: "dev@example.com", envVar: "DEEPGRAM_API_KEY", injectHeader: "Authorization", credentialFormat: "Token {}"
    )
    let reservedKC = AgentPermissionProfile.ProxyCredential(
        name: "bad1", upstream: "https://api.example.com", keychainService: "Claude Code-credentials-1234", envVar: "MY_KEY"
    )
    let httpUpstream = AgentPermissionProfile.ProxyCredential(
        name: "bad2", upstream: "http://api.example.com", keychainService: "svc", envVar: "MY_KEY"
    )
    let badEnv = AgentPermissionProfile.ProxyCredential(
        name: "bad3", upstream: "https://api.example.com", keychainService: "svc", envVar: "PATH"
    )
    let usable = ProxyCredentialRule.usable([valid, reservedKC, httpUpstream, badEnv])
    #expect(usable.count == 1)
    #expect(usable[0].name == "deepgram" && usable[0].upstream == "https://api.deepgram.com")
    #expect(ProxyCredentialRule.keyringURI(usable[0]) == "keyring://deepgram-api/dev@example.com")

    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.proxyCredentials = [valid]
    var input = claudeInput(root, project: project, workerID: "pcred")
    input.profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    input.modelDomains = ["api.anthropic.com"]
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    #expect(plan.proxyCredentials == usable)
    #expect(plan.arguments(helper: helper).contains("--trust-proxy-ca"))
    #expect(plan.authority.contains { $0.hasPrefix("proxy cred deepgram https://api.deepgram.com keyring://deepgram-api/dev@example.com DEEPGRAM_API_KEY Authorization Token {}") })
    let doc = plan.policyDocument()
    let net = try #require(doc["network"] as? [String: Any])
    #expect(net["credentials"] as? [String] == ["deepgram"])
    let custom = try #require((net["custom_credentials"] as? [String: [String: Any]])?["deepgram"])
    #expect(custom["upstream"] as? String == "https://api.deepgram.com")
    #expect(custom["credential_key"] as? String == "keyring://deepgram-api/dev@example.com")
    #expect(custom["env_var"] as? String == "DEEPGRAM_API_KEY")

    // Editor (no network / no shell) never receives proxy credentials.
    var editorInput = claudeInput(root, project: project, workerID: "pcred-ed")
    editorInput.profile = AgentRoleCatalog.preset(AgentRoleID.editor).profile(for: project)
    editorInput.modelDomains = ["api.anthropic.com"]
    let editorPlan = try ExternalSandboxPlanner.plan(editorInput, helper: .success(helper)).get()
    #expect(editorPlan.proxyCredentials.isEmpty)
    #expect(!editorPlan.arguments(helper: helper).contains("--trust-proxy-ca"))

    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [package, package.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()]
        .map { $0.appendingPathComponent(".build/nono/nono").path }
    if let nono = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
        let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: doc, fixture: root)
        #expect(code == 0 && (stdout + stderr).contains("Result: valid"), "\(stdout + stderr)")
    }
}

/// The `browsers` access set allows Chromium-based engines (Google Chrome, Chromium, Playwright, Puppeteer, Electron)
/// to register their per-PID `*.MachPortRendezvousServer.<pid>` Mach port via `bootstrap_check_in` under the external
/// boundary, for both providers, without opening system Mach services or user browser data.
@Test func browsersSetAllowsChromiumMachPortRendezvousOnly() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["browsers"]
    #expect(project.commandSandbox(extraRoots: [])?.browserMachRendezvous == true)

    let claudePlan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "br-c"), helper: .success(helper)).get()
    var codexIn = claudeInput(root, project: project, workerID: "br-x")
    codexIn.profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let codexPlan = try ExternalSandboxPlanner.plan(codexIn, helper: .success(helper)).get()

    for plan in [claudePlan, codexPlan] {
        #expect(plan.allowBrowserMachRendezvous)
        #expect(plan.authority.contains("browser mach-register"))
        let doc = plan.policyDocument()
        let rules = try #require(doc["unsafe_macos_seatbelt_rules"] as? [String])
        #expect(ExternalSandboxPlan.browserMachRendezvousRules.allSatisfy { rules.contains($0) })
    }

    // Without the `browsers` set, `mach-register` is absent and authority differs so toggling the preset replaces the worker.
    project.accessPresets = []
    #expect(project.commandSandbox(extraRoots: [])?.browserMachRendezvous == nil)
    let withoutPlan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "br-off"), helper: .success(helper)).get()
    #expect(!withoutPlan.allowBrowserMachRendezvous)
    #expect(!withoutPlan.authority.contains("browser mach-register"))
    #expect(claudePlan.authority != withoutPlan.authority)
    let withoutRules = (withoutPlan.policyDocument()["unsafe_macos_seatbelt_rules"] as? [String]) ?? []
    #expect(!withoutRules.contains { $0.contains("mach-register") })

    // Reader (no shell) never receives the `browsers` Mach registration rule.
    project.accessPresets = ["browsers"]
    var readerIn = claudeInput(root, project: project, workerID: "br-r")
    readerIn.profile = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project)
    let readerPlan = try ExternalSandboxPlanner.plan(readerIn, helper: .success(helper)).get()
    #expect(!readerPlan.allowBrowserMachRendezvous)

    // Pinned nono helper validates the emitted profile when present.
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [package, package.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()]
        .map { $0.appendingPathComponent(".build/nono/nono").path }
    if let nono = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
        let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: claudePlan.policyDocument(), fixture: root)
        #expect(code == 0 && (stdout + stderr).contains("Result: valid"), "\(stdout + stderr)")
    }
}

/// The first text argument decides like Seatbelt: the last rule for the operation that matches the path wins.
private func seatbeltAllows(_ operation: String, _ path: String, rules: [String]) throws -> Bool? {
    var result: Bool?
    for rule in rules where rule.contains(" \(operation) ") {
        let matched: Bool
        if let start = rule.range(of: "(regex #\""), let end = rule.range(of: "\"))", options: .backwards) {
            let regex = try NSRegularExpression(pattern: String(rule[start.upperBound..<end.lowerBound]))
            matched = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
        } else { matched = rule.contains("(literal \"\(path)\")") }
        if matched { result = rule.hasPrefix("(allow ") }
    }
    return result
}

@Test(.tags(.critical)) func developmentEnvFilesStayClosedInOtherFoldersAndForWriting() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let shared = root.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    var project = Project(path: root.appendingPathComponent("project").path)
    project.extraRoots = [.init(path: shared.path, writable: true)]
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "se5"), helper: .success(helperFromFixture())).get()
    #expect(plan.readsDevelopmentEnv)
    let rules = plan.policyDocument()["unsafe_macos_seatbelt_rules"] as! [String], other = shared.resolvingSymlinksInPath().path
    for name in [".env", ".env.local", ".env.development"] {
        #expect(try seatbeltAllows("file-read-data", plan.project + "/" + name, rules: rules) == true)
        #expect(try seatbeltAllows("file-write*", plan.project + "/" + name, rules: rules) == false)
        #expect(try seatbeltAllows("file-read-data", other + "/" + name, rules: rules) == false)
        #expect(try seatbeltAllows("file-write*", other + "/" + name, rules: rules) == false)
    }
    #expect(try seatbeltAllows("file-read-data", plan.project + "/.env.production", rules: rules) == false)
}

@Test(.tags(.critical)) func huggingFaceTokensStayClosedInsideThePythonSet() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = root.appendingPathComponent("home/.cache/huggingface")
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    var project = Project(path: root.appendingPathComponent("project").path)
    project.accessPresets = ["python"]
    var input = claudeInput(root, project: project, workerID: "hf1")
    // The set names the real home; the fixture has its own.
    input.profile.commandSandbox?.write.append(cache.path)
    let helper = try helperFromFixture()
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    let folder = cache.resolvingSymlinksInPath().path
    #expect(plan.grants.contains { $0.mode == .allow && $0.path == folder })
    #expect(plan.deniedSecretFiles.starts(with: [folder + "/token", folder + "/stored_tokens"]))
    let document = plan.policyDocument(), session = document["unsafe_macos_seatbelt_rules"] as! [String]
    let commands = (document["command_policies"] as! [String: Any])["commands"] as! [String: Any]
    let pgrep = ((commands["pgrep"] as! [String: Any])["sandbox"] as! [String: Any])["unsafe_macos_seatbelt_rules"] as! [String]
    for rules in [session, pgrep] {
        for name in ["token", "stored_tokens"] {
            #expect(try seatbeltAllows("file-read-data", folder + "/" + name, rules: rules) == false)
            #expect(try seatbeltAllows("file-write*", folder + "/" + name, rules: rules) == false)
        }
        #expect(try seatbeltAllows("file-read-data", folder + "/hub/model.bin", rules: rules) == nil)
    }
    #expect(plan.authority.contains("closed file " + folder + "/token"))
    // A direct grant of the older folder is covered too, and without a grant around the files there is no rule.
    let legacy = root.appendingPathComponent("home/.huggingface")
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
    input.profile.commandSandbox?.write.append(legacy.path)
    #expect(try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get().deniedSecretFiles.contains(legacy.resolvingSymlinksInPath().path + "/token"))
    var bare = claudeInput(root, project: project, workerID: "hf2"); bare.home = URL(fileURLWithPath: "/nonexistent-home")
    #expect(try ExternalSandboxPlanner.plan(bare, helper: .success(helper)).get().deniedSecretFiles.isEmpty)
    #expect(Set(ExternalSandboxPlanner.huggingFaceTokenPaths).isSubset(of: ExternalSandboxPlanner.protectedHomePaths))
}

/// A scheduled run has no cross-chat tools, so its own process must not reach their files either.
@Test(.tags(.critical)) func scheduledWorkerCannotReadTheChatDirectoryFiles() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = Project(path: root.appendingPathComponent("project").path)
    for engine in ["claude", "codex"] {
        let role = AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project)
        var input = engine == "claude" ? claudeInput(root, project: project, workerID: "sch")
            : CodexIntegration.boundaryInput(project: project.path, profile: role, root: root, inbox: root.appendingPathComponent("inbox"))
        input.home = root.appendingPathComponent("home")
        input.profile = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true).running(role)
        let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helperFromFixture())).get()
        let data = Locations.root.resolvingSymlinksInPath().path
        for path in [data, data + "/" + ChatDirectory.fileName, data + "/chat-index.sqlite", data + "/metadata.sqlite"] {
            #expect(!plan.grants.contains { path == $0.path || path.hasPrefix($0.path + "/") }, "\(engine) \(path)")
        }
    }
    #expect(ExternalSandboxPlanner.mediatedCommandNames == ["codesign", "security", "git", "gh", "pgrep", "ssh"])
}

/// Shell executables are denied only when the adapter asks for it and the role has no shell.
/// The shape of `AgentAssistantInvestigationAccess` in every adapter.
@Test(.tags(.critical)) func readOnlyShellOffProfileWithoutNetworkReachesOnlyTheModelDomains() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let profile = AgentPermissionProfile(filesystem: .readOnly, network: false, webSearch: false, shell: .off,
                                         browser: .off, connectors: .off, approvals: .blocked)
    var input = ExternalSandboxPlanner.Input(project: root.appendingPathComponent("project").path, profile: profile,
                                             providerHome: root.appendingPathComponent("codex-home"), providerExecutable: root.appendingPathComponent("codex"),
                                             resources: root.appendingPathComponent("resources"), workerID: "invest", home: root.appendingPathComponent("home"))
    input.attachmentDirectories = []; input.includeSharedSkills = false; input.denyShellExecution = true
    // Without a reachable model there is nothing to run.
    #expect(ExternalSandboxPlanner.eligibility(profile) == .networkOff)
    guard case .failure(.networkOff) = ExternalSandboxPlanner.plan(input, helper: .success(helper)) else { Issue.record("Planned without network"); return }

    input.modelDomains = ["api.anthropic.com"]
    #expect(ExternalSandboxPlanner.eligibility(profile, modelDomains: input.modelDomains) == nil)
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get(), document = plan.policyDocument()
    #expect(plan.readOnlyProject && plan.grants.contains(.init(.read, plan.project)))
    #expect(plan.allowedDomains == ["api.anthropic.com"])
    #expect((document["network"] as? [String: [String]])?["allow_domain"] == ["api.anthropic.com"])
    #expect(plan.denyShellExecution && plan.commands.isEmpty)

    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let nono = package.appendingPathComponent(".build/nono/nono").path
    if FileManager.default.isExecutableFile(atPath: nono) {
        let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: document, fixture: root)
        #expect(code == 0 && (stdout + stderr).contains("Result: valid"), "\(stdout + stderr)")
    }
}

@Test func shellExecutionIsDeniedOnlyForAShellOffRoleThatAsksForIt() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    func plan(_ role: String, deny: Bool) throws -> ExternalSandboxPlan {
        var input = claudeInput(root, project: project, workerID: "sh-off")
        #expect(!input.denyShellExecution)
        input.profile = AgentRoleCatalog.preset(role).profile(for: project)
        input.denyShellExecution = deny
        return try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    }
    func rules(_ plan: ExternalSandboxPlan) -> [String] { plan.policyDocument()["unsafe_macos_seatbelt_rules"] as? [String] ?? [] }

    let denied = try plan(AgentRoleID.reader, deny: true)
    #expect(denied.denyShellExecution && denied.authority.contains("deny shell exec"))
    for shell in ["/bin/sh", "/bin/bash", "/bin/zsh", "/opt/homebrew/bin/fish", "/usr/local/bin/bash"] {
        #expect(rules(denied).contains("(deny process-exec* (literal \"\(shell)\"))"), "\(shell)")
    }
    // The last matching rule wins, so nothing may follow the denies.
    #expect(Array(rules(denied).suffix(ExternalSandboxPlan.shellDenyRules.count)) == ExternalSandboxPlan.shellDenyRules)
    #expect(!rules(denied).contains { $0.contains("python") })

    let native = try plan(AgentRoleID.reader, deny: false)
    let developer = try plan(AgentRoleID.developer, deny: true)
    for open in [native, developer] {
        #expect(!open.denyShellExecution && !open.authority.contains("deny shell exec"))
        #expect(!rules(open).contains { $0.contains("deny process-exec") })
    }
    #expect(native.authority != denied.authority)

    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let nono = package.appendingPathComponent(".build/nono/nono").path
    if FileManager.default.isExecutableFile(atPath: nono) {
        let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: denied.policyDocument(), fixture: root)
        #expect(code == 0 && (stdout + stderr).contains("Result: valid"), "\(stdout + stderr)")
    }
}

// MARK: - Shared skills

@Test(.tags(.critical)) func plannerGrantsExistingSharedSkillsReadOnlyWithoutProjectSettings() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let helper = try helperFromFixture()
    let home = root.appendingPathComponent("home"), project = Project(path: root.appendingPathComponent("project").path)
    func path(_ sub: String) -> String { ExternalSandboxPlanner.canonical(home.appendingPathComponent(sub).path) }
    for sub in [".agents/skills/foo", ".claude/skills"] {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    for role in [AgentRoleID.developer, AgentRoleID.reader] {
        let profile = AgentRoleCatalog.preset(role).profile(for: project)
        #expect(profile.extraRoots.isEmpty && !(project.accessPresets ?? []).contains("agent-clis"))
        var claude = claudeInput(root, project: project, workerID: "skills1")
        claude.profile = profile
        var codex = CodexIntegration.boundaryInput(project: project.path, profile: profile, root: root, inbox: root.appendingPathComponent("inbox"))
        codex.home = home
        for input in [claude, codex] {
            let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
            for sub in [".agents/skills", ".claude/skills"] {
                #expect(plan.grants.filter { $0.path == path(sub) } == [.init(.read, path(sub))])
                #expect(plan.secretFileRoots.contains(path(sub)) && !plan.secretFileWritableRoots.contains(path(sub)))
            }
            #expect(!plan.grants.contains { [path(".codex/skills"), path(""), path(".claude"), path(".agents")].contains($0.path) })
        }
        claude.includeSharedSkills = false
        #expect(try !ExternalSandboxPlanner.plan(claude, helper: .success(helper)).get().grants.contains { $0.path.hasSuffix("/skills") })
    }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex/skills"), withIntermediateDirectories: true)
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "skills2"), helper: .success(helper)).get()
    #expect(plan.grants.contains(.init(.read, path(".codex/skills"))))
}

@Test(.tags(.critical)) func plannerFollowsOnlySafeSharedSkillLinks() throws {
    let root = try fixtureProject(), manager = FileManager.default
    defer { try? manager.removeItem(at: root) }
    let home = root.appendingPathComponent("home"), project = Project(path: root.appendingPathComponent("project").path)
    for sub in [".agents/skills/foo", ".claude/skills", "custom-skills/ext", ".ssh"] {
        try manager.createDirectory(at: home.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    try manager.createDirectory(at: ExternalSandboxLocations.root, withIntermediateDirectories: true)
    let links = ["foo": home.appendingPathComponent(".agents/skills/foo"), "ext": home.appendingPathComponent("custom-skills/ext"),
                 "home": home, "claude": home.appendingPathComponent(".claude"), "ssh": home.appendingPathComponent(".ssh"),
                 "state": ExternalSandboxLocations.root]
    for (name, target) in links {
        try manager.createSymbolicLink(at: home.appendingPathComponent(".claude/skills/" + name), withDestinationURL: target)
    }
    let plan = try ExternalSandboxPlanner.plan(claudeInput(root, project: project, workerID: "skills3"), helper: .success(try helperFromFixture())).get()
    func path(_ url: URL) -> String { ExternalSandboxPlanner.canonical(url.path) }
    #expect(plan.grants.contains(.init(.read, path(links["ext"]!))))
    for name in ["foo", "home", "claude", "ssh", "state"] {
        #expect(!plan.grants.contains { $0.path == path(links[name]!) }, "\(name)")
    }
}

// MARK: - Mediated ssh

private let sshKeyBody = Data(Array("openssh-key-v1\0".utf8) + [0, 0, 0, 4] + Array("none".utf8) + [UInt8](repeating: 0, count: 32)).base64EncodedString()
private func sshProject(_ root: URL, targets: [AgentPermissionProfile.SSHTarget], keys: [String], knownHosts: String?) throws -> Project {
    let ssh = root.appendingPathComponent("home/.ssh")
    try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
    for key in keys {
        try Data("-----BEGIN OPENSSH PRIVATE KEY-----\n\(sshKeyBody)\n-----END OPENSSH PRIVATE KEY-----\n".utf8).write(to: ssh.appendingPathComponent(key))
    }
    if let knownHosts { try Data(knownHosts.utf8).write(to: ssh.appendingPathComponent("known_hosts")) }
    var project = Project(path: root.appendingPathComponent("project").path)
    project.sshTargets = targets
    return project
}
private func sshPlan(_ root: URL, _ project: Project, workerID: String = "ssh1", addOns: Set<RoleAddOn> = [.ssh],
                     sandboxRoot: URL? = nil) throws -> ExternalSandboxPlan {
    var input = claudeInput(root, project: project, workerID: workerID)
    input.profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project, addOns: addOns)
    input.sandboxRoot = sandboxRoot
    return try ExternalSandboxPlanner.plan(input, helper: .success(helperFromFixture())).get()
}
private let sshTargetA = AgentPermissionProfile.SSHTarget(host: "a.example.com", user: "deploy", keyName: "key_a")
private let sshTargetB = AgentPermissionProfile.SSHTarget(host: "b.example.com", user: "root", keyName: "key_b", port: 2222)
private let sshKnownHosts = "a.example.com ssh-ed25519 AAAA\n[b.example.com]:2222 ssh-ed25519 BBBB\nother.example.com ssh-ed25519 CCCC\n"

@Test(.tags(.critical)) func mediatedSSHOpensOneKeyPerTargetAndNothingToTheSession() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try sshProject(root, targets: [sshTargetA, sshTargetB], keys: ["key_a", "key_b"], knownHosts: sshKnownHosts)
    let plan = try sshPlan(root, project)
    #expect(plan.activeSSHTargets == [sshTargetA, sshTargetB] && plan.skippedSSHTargets.isEmpty && plan.sshNotice() == nil)
    let ssh = ExternalSandboxPlanner.canonical(root.appendingPathComponent("home/.ssh").path)
    #expect(!plan.grants.contains { $0.path == ssh || $0.path.hasPrefix(ssh + "/") || $0.path.contains("ssh-known-hosts") })

    let commands = try #require((plan.policyDocument()["command_policies"] as? [String: Any])?["commands"] as? [String: Any])
    let policy = try #require(commands["ssh"] as? [String: Any])
    #expect(policy["executable"] as? String == "/usr/bin/ssh" && policy["allow_direct_exec_bypass"] == nil && policy["can_use"] == nil)
    let session = try #require((policy["from"] as? [String: Any])?["session"] as? [String: Any])
    let base = try #require(session["sandbox"] as? [String: Any])
    #expect((base["network"] as? [String: Bool]) == ["allow_all": false] && base["keychain_access"] == nil && base["argv_prepend"] == nil)
    #expect((base["fs_read_file"] as? [String])?.contains { $0.hasPrefix(ssh) } == false)

    let intercept = try #require(policy["intercept"] as? [[String: Any]])
    #expect(intercept.count == 2)
    for (index, target) in [sshTargetA, sshTargetB].enumerated() {
        #expect(((intercept[index]["match"] as? [String: Any])?["argv"] as? [String: [String]]) == ["prefix": [SSHTargetRule.destination(target)]])
        let route = try #require(intercept[index]["sandbox"] as? [String: Any])
        let access = plan.sshAccess[index], knownHosts = access.knownHostsFile(worker: plan.worker).path
        let files = try #require(route["fs_read_file"] as? [String]), folders = try #require(route["fs_read"] as? [String])
        // Its own key and host keys only: neither the folder nor the other target's key.
        #expect(files.filter { $0.hasPrefix(ssh) } == [ssh + "/" + target.keyName] && files.contains(knownHosts))
        #expect(files.filter { $0.contains("/ssh-known-hosts/") }.count == 1 && folders == base["fs_read"] as? [String] && !folders.contains { $0.hasPrefix(ssh) })
        #expect((route["network"] as? [String: Bool]) == ["allow_all": true] && route["keychain_access"] == nil)
        let rules = route["unsafe_macos_seatbelt_rules"] as? [String] ?? []
        #expect(!rules.contains { $0.contains(".ssh") })
        for rule in ProjectSecretFiles.commandRules(roots: plan.secretFileRoots, writable: plan.secretFileWritableRoots) { #expect(rules.contains(rule)) }
        let environment = try #require(route["environment"] as? [String: Any]), allowed = try #require(environment["allow_vars"] as? [String])
        #expect(!allowed.contains { $0.hasPrefix("SSH_") || $0.hasPrefix("LD_") || $0.hasPrefix("DYLD_") || $0.contains("GIT_") })
        #expect((environment["set_vars"] as? [String: String]) == ["HOME": ExternalSandboxPlanner.canonical(root.appendingPathComponent("home").path)])
        let prepend = try #require(route["argv_prepend"] as? [String])
        #expect(prepend.prefix(2) == ["-F", "/dev/null"] && prepend.suffix(3) == ["-i", access.keyFile, "--"])
        for option in ["BatchMode=yes", "ProxyCommand=none", "ProxyJump=none", "PermitLocalCommand=no", "ForwardAgent=no", "ClearAllForwardings=yes",
                       "ControlPath=none", "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "GlobalKnownHostsFile=/dev/null", "UserKnownHostsFile=\"\(knownHosts)\"",
                       "KnownHostsCommand=none", "IdentitiesOnly=yes", "IdentityAgent=none", "PKCS11Provider=none", "SecurityKeyProvider=internal",
                       "RequestTTY=no", "EscapeChar=none", "User=\(target.user)", "HostName=\(target.host)", "Port=\(target.port ?? 22)"] {
            #expect(zip(prepend, prepend.dropFirst()).contains { $0 == "-o" && $1 == option }, "\(option)")
        }
    }
    #expect(plan.sshAccess.map(\.knownHosts) == ["a.example.com ssh-ed25519 AAAA\n", "[b.example.com]:2222 ssh-ed25519 BBBB\n"])
}

/// nono evaluates deny, allow, then the default; the same order here shows which argument lists start ssh.
@Test(.tags(.critical)) func mediatedSSHRefusesOptionsBareSessionsAndOtherHosts() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try sshProject(root, targets: [sshTargetA], keys: ["key_a"], knownHosts: sshKnownHosts)
    let plan = try sshPlan(root, project)
    let command = try #require(plan.commands.first { $0.name == "ssh" })
    func matches(_ rule: ExternalSandboxCommand.ArgumentRule, _ argv: [String]) -> Bool {
        switch rule {
        case .exact(let value): argv == value
        case .prefix(let value): argv.starts(with: value)
        case .contains(let value): argv.indices.contains { argv[$0...].starts(with: value) }
        }
    }
    func starts(_ argv: [String]) -> Bool {
        !command.refusals.contains { matches($0.rule, argv) } && command.arguments?.contains { matches($0, argv) } == true
    }
    let target = "deploy@a.example.com"
    let allowed = [[target, "id"], [target, "rsync", "--server", "."], [target, "-F", "/tmp/cfg", "id"]]
    let refused = [[target], [], ["-oProxyCommand=x", target, "id"], ["-F/path", target, "id"], ["-I/lib", target, "id"], ["-v", target, "id"], ["-tt", target, "id"],
                   ["--", target, "id"], ["-l", "root", "a.example.com", "id"], ["a.example.com", "id"], ["root@a.example.com", "id"],
                   ["deploy@a.example.com.evil.example", "id"], ["ssh://" + target, "id"], ["other@example.com", "id"]]
        + ExternalSandboxPlanner.sshRefusedOptions.map { [$0, "x", target, "id"] }
    for argv in allowed { #expect(starts(argv), "\(argv)") }
    for argv in refused { #expect(!starts(argv), "\(argv)") }
    // An option after the host stays a remote argument: the prepended list ends with `--`.
    #expect(command.routes.allSatisfy { $0.sandbox.prependArguments.last == "--" })

    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let nono = package.appendingPathComponent(".build/nono/nono").path
    if FileManager.default.isExecutableFile(atPath: nono) {
        let (code, stdout, stderr) = try runPinnedNono(nono, ["profile", "validate", "/dev/stdin"], document: plan.policyDocument(), fixture: root)
        #expect(code == 0 && (stdout + stderr).contains("Result: valid"), "\(stdout + stderr)")
        for argv in allowed + refused {
            let status = try pinnedNonoWhyStatus(runPinnedNono(nono, ["why", "--json", "--profile", "/dev/stdin", "--command", "ssh", "--"] + argv,
                                                               document: plan.policyDocument(), fixture: root))
            #expect(status == (allowed.contains(argv) ? "allowed" : "denied"), "\(argv)")
        }
    }
}

@Test(.tags(.critical)) func mediatedSSHNeedsTheAddOnAShellAndNetwork() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    var project = try sshProject(root, targets: [sshTargetA], keys: ["key_a"], knownHosts: sshKnownHosts)
    let without = try sshPlan(root, project, addOns: [])
    #expect(!without.commands.contains { $0.name == "ssh" } && without.sshAccess.isEmpty && without.sshNotice() == nil)
    // Targets in the profile alone do not open a role without network or a shell.
    let profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project, addOns: [.ssh])
    #expect(profile.commandSandbox?.sshTargets == [sshTargetA])
    for change in [{ $0.network = false }, { $0.shell = .off }] as [(inout AgentPermissionProfile) -> Void] {
        var input = claudeInput(root, project: project, workerID: "ssh2")
        input.profile = profile; change(&input.profile); input.modelDomains = ["api.anthropic.com"]
        let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helperFromFixture())).get()
        #expect(!plan.commands.contains { $0.name == "ssh" } && plan.sshAccess.isEmpty && plan.skippedSSHTargets.isEmpty)
    }
    // The domain list of the session does not close ssh (verified against nono 0.83.0).
    project.allowedDomains = ["api.github.com"]
    var input = claudeInput(root, project: project, workerID: "ssh3")
    input.profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project, addOns: [.ssh]); input.modelDomains = ["api.anthropic.com"]
    let filtered = try ExternalSandboxPlanner.plan(input, helper: .success(helperFromFixture())).get()
    let route = try #require(filtered.commands.first { $0.name == "ssh" }?.routes.first)
    #expect(filtered.allowedDomains?.contains("api.github.com") == true && route.sandbox.network && route.sandbox.allowDomains == nil)
}

@Test(.tags(.critical)) func sshAuthorityFollowsTheTargetsAndHostKeysNotTheWorker() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try sshProject(root, targets: [sshTargetA, sshTargetB], keys: ["key_a", "key_b"], knownHosts: sshKnownHosts)
    let first = try sshPlan(root, project, workerID: "w1"), second = try sshPlan(root, project, workerID: "w2")
    #expect(first.authority == second.authority && first.authority.contains { $0.hasPrefix("command ssh ") && $0.contains("/key_a") })
    var rekeyed = project; rekeyed.sshTargets?[0].keyName = "key_b"
    #expect(try sshPlan(root, rekeyed).authority != first.authority)
    let knownHosts = root.appendingPathComponent("home/.ssh/known_hosts")
    try Data((sshKnownHosts + "a.example.com ssh-rsa DDDD\n").utf8).write(to: knownHosts)
    #expect(try sshPlan(root, project).authority != first.authority)

    let worker = try sshPlan(root, project, workerID: "ssh-" + UUID().uuidString.lowercased(),
                             sandboxRoot: root.appendingPathComponent("sandbox"))
    defer { worker.removeWorkerFolder() }
    try worker.materialize()
    let file = worker.sshAccess[0].knownHostsFile(worker: worker.worker)
    #expect(try String(contentsOf: file, encoding: .utf8) == "a.example.com ssh-ed25519 AAAA\na.example.com ssh-rsa DDDD\n")
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    // The session may not replace the trusted host keys.
    #expect(!worker.grants.contains { $0.mode == .allow && file.path.hasPrefix($0.path + "/") })
}

@Test func sshNoticeNamesEverySkippedTargetOnceAndClearsAfterTheFix() throws {
    let root = try fixtureProject()
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try sshProject(root, targets: [sshTargetA, sshTargetB], keys: ["key_a"], knownHosts: sshKnownHosts)
    let ssh = root.appendingPathComponent("home/.ssh"), encrypted = "-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n"
    var plan = try sshPlan(root, project)
    #expect(plan.activeSSHTargets == [sshTargetA] && plan.skippedSSHTargets == [.init(target: sshTargetB, reason: .keyMissing)])
    try Data(encrypted.utf8).write(to: ssh.appendingPathComponent("key_b"))
    plan = try sshPlan(root, project)
    #expect(plan.skippedSSHTargets.map(\.reason) == [.keyEncrypted])
    let noTargets = try sshPlan(root, project, addOns: [])
    try Data(encrypted.utf8).write(to: ssh.appendingPathComponent("key_a"))
    let broken = try sshPlan(root, project)
    // Nothing opens, but the process is replaced, so the user sees why.
    #expect(!broken.commands.contains { $0.name == "ssh" } && broken.authority != noTargets.authority)

    for reason in SSHTargetSkipReason.allCases {
        var shown = plan
        shown.skippedSSHTargets = [sshTargetA, sshTargetA, sshTargetB].map { .init(target: $0, reason: reason) }
        let texts = try [AppLanguage.russian, .english].map { try #require(shown.sshNotice(language: $0)) }
        #expect(texts[0] != texts[1])
        for text in texts {
            #expect(text.contains("project") && text.components(separatedBy: "deploy@a.example.com").count == 2 && text.contains("root@b.example.com:2222"))
            #expect(!text.contains("key_a") && !text.contains("key_b"))
        }
    }
    _ = try sshProject(root, targets: [], keys: ["key_a", "key_b"], knownHosts: nil)
    let fixed = try sshPlan(root, project)
    #expect(fixed.activeSSHTargets.count == 2 && fixed.sshNotice() == nil)
}

private func mcpHostFixture(script: String) throws -> (root: URL, plan: ExternalSandboxPlan, resources: URL) {
    let root = try fixtureProject()
    let helper = try helperFromFixture()
    let project = Project(path: root.appendingPathComponent("project").path)
    let profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let resources = root.appendingPathComponent("resources")
    try Data(script.utf8).write(to: resources.appendingPathComponent("SandboxRuntime/mcp_host.py"))
    var input = ExternalSandboxPlanner.Input(
        project: project.path, profile: profile,
        providerHome: root.appendingPathComponent("codex-home"),
        providerExecutable: root.appendingPathComponent("codex"),
        resources: resources,
        workerID: "host-" + UUID().uuidString.lowercased(),
        home: root.appendingPathComponent("home")
    )
    input.sandboxRoot = root.appendingPathComponent("sandbox")
    let plan = try ExternalSandboxPlanner.plan(input, helper: .success(helper)).get()
    try plan.materialize()
    return (root, plan, resources)
}

@Test(.tags(.critical)) func mcpHostStartReportsEarlyExitStatusAndRedactedStderr() async throws {
    let fixture = try mcpHostFixture(script: """
    import sys
    sys.stderr.write("boot failure: API_KEY=supersecretvalue123456789 token=sk-1234567890abcdefghijklmnop\\n")
    sys.stderr.flush()
    sys.exit(7)
    """)
    defer { fixture.plan.removeWorkerFolder(); try? FileManager.default.removeItem(at: fixture.root) }
    let host = ExternalSandboxHost(plan: fixture.plan, resources: fixture.resources, startupTimeout: 2)
    do {
        try await host.start()
        Issue.record("Expected MCP host startup failure")
    } catch let error as ClientFailure {
        let message = error.localizedDescription
        #expect(message.contains("EOF"), "\(message)")
        #expect(message.contains("exit 7") || message.contains("код 7"), "\(message)")
        #expect(message.contains("boot failure:"), "\(message)")
        #expect(message.contains("[REDACTED]"), "\(message)")
        #expect(!message.contains("supersecretvalue123456789"), "\(message)")
        #expect(!message.contains("sk-1234567890abcdefghijklmnop"), "\(message)")
    }
    #expect(await !host.isRunning)
}

@Test(.tags(.critical)) func mcpHostStartReportsSignalTermination() async throws {
    let fixture = try mcpHostFixture(script: """
    import os, signal, sys
    sys.stderr.write("fatal before ready\\n")
    sys.stderr.flush()
    os.kill(os.getpid(), signal.SIGKILL)
    """)
    defer { fixture.plan.removeWorkerFolder(); try? FileManager.default.removeItem(at: fixture.root) }
    let host = ExternalSandboxHost(plan: fixture.plan, resources: fixture.resources, startupTimeout: 2)
    do {
        try await host.start()
        Issue.record("Expected MCP host startup failure")
    } catch let error as ClientFailure {
        let message = error.localizedDescription
        #expect(message.contains("EOF"), "\(message)")
        #expect(message.contains("signal 9") || message.contains("сигнал 9"), "\(message)")
        #expect(message.contains("fatal before ready"), "\(message)")
    }
    #expect(await !host.isRunning)
}

@Test(.tags(.critical)) func mcpHostStartReportsTimeoutWithStderr() async throws {
    let fixture = try mcpHostFixture(script: """
    import sys, time
    sys.stderr.write("stalled during bind\\n")
    sys.stderr.flush()
    time.sleep(30)
    """)
    defer { fixture.plan.removeWorkerFolder(); try? FileManager.default.removeItem(at: fixture.root) }
    let host = ExternalSandboxHost(plan: fixture.plan, resources: fixture.resources, startupTimeout: 0.25)
    do {
        try await host.start()
        Issue.record("Expected MCP host startup timeout")
    } catch let error as ClientFailure {
        let message = error.localizedDescription
        #expect(message.contains("timeout") || message.contains("тайм-аут"), "\(message)")
        #expect(!message.contains("EOF"), "\(message)")
        #expect(message.contains("stalled during bind"), "\(message)")
    }
    #expect(await !host.isRunning)
}

@Test(.tags(.critical)) func mcpHostStartBoundsLargeStderrWithoutPipeDeadlock() async throws {
    // 128 KiB exceeds the 64 KiB macOS pipe buffer; without continuous draining both cases would deadlock.
    let failing = try mcpHostFixture(script: """
    import sys
    sys.stderr.write("E" * 131072 + "\\n")
    sys.stderr.flush()
    sys.exit(2)
    """)
    defer { failing.plan.removeWorkerFolder(); try? FileManager.default.removeItem(at: failing.root) }
    let failingHost = ExternalSandboxHost(plan: failing.plan, resources: failing.resources, startupTimeout: 3)
    do {
        try await failingHost.start()
        Issue.record("Expected MCP host startup failure")
    } catch let error as ClientFailure {
        let message = error.localizedDescription
        #expect(message.contains("EOF"), "\(message)")
        #expect(message.contains("exit 2") || message.contains("код 2"), "\(message)")
        #expect(message.contains("…"), "\(message)")
        #expect(message.count < 900, "Expected bounded error message, got \(message.count) chars")
    }

    let succeeding = try mcpHostFixture(script: """
    import sys, time
    sys.stderr.write("W" * 131072 + "\\n")
    sys.stderr.flush()
    print("ready", flush=True)
    time.sleep(30)
    """)
    defer { succeeding.plan.removeWorkerFolder(); try? FileManager.default.removeItem(at: succeeding.root) }
    let okHost = ExternalSandboxHost(plan: succeeding.plan, resources: succeeding.resources, startupTimeout: 3)
    try await okHost.start()
    #expect(await okHost.isRunning)
    await okHost.stop()
    #expect(await !okHost.isRunning)
}
