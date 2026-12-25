@testable import ACPAdapter
import AgentContract
@testable import ClaudeAdapter
@testable import CodexAdapter
@testable import ContextCore
import Foundation
import Testing

/// Golden tests locking down generated app-owned MCP descriptors across all 3 adapters
/// (Claude `--mcp-config`, Codex thread config overrides, ACP `mcpServers`) and all 4 restricted roles
/// (`reader`, `editor`, `developer`, `routine-operator`), plus `developer` with `userChrome` + `mail` add-ons
/// and `routine-operator` with the job's connector opt-in.
private struct MCPGoldenFixture {
    let root: URL
    let resources: URL
    let browserRoot: URL
    let stateDir: URL
    let mailDir: URL
    let environmentID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    let profileID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    let chatID = "chat-golden-1"
    let browserGrant: BrowserProfileGrant
    let userChromeGrant: AgentUserChromeGrant
    let mailGrant: AgentMailGrant
    let chatDirectoryArgs: [String]

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sb-mcp-golden-\(UUID().uuidString)")
        resources = root.appendingPathComponent("Resources", isDirectory: true)
        browserRoot = root.appendingPathComponent("browser", isDirectory: true)
        stateDir = root.appendingPathComponent("user-chrome", isDirectory: true)
        mailDir = root.appendingPathComponent("mail", isDirectory: true)
        for dir in [
            resources.appendingPathComponent("BrowserRuntime"),
            resources.appendingPathComponent("UserChromeRuntime"),
            resources.appendingPathComponent("ChatDirectoryRuntime"),
            resources.appendingPathComponent("MailRuntime"),
            browserRoot, stateDir, mailDir
        ] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for file in [
            resources.appendingPathComponent("BrowserRuntime/server.py"),
            resources.appendingPathComponent("UserChromeRuntime/server.py"),
            resources.appendingPathComponent("ChatDirectoryRuntime/server.py"),
            resources.appendingPathComponent("MailRuntime/server.py"),
            browserRoot.appendingPathComponent("runtime.json"),
            stateDir.appendingPathComponent("cap.json"),
            mailDir.appendingPathComponent("mail-cap.json")
        ] {
            try Data("{}".utf8).write(to: file)
        }
        browserGrant = BrowserProfileGrant(environment: environmentID,
                                           generation: UUID(uuidString: "99999999-8888-7777-6666-555555555555")!)
        userChromeGrant = AgentUserChromeGrant(chatID: chatID, profileID: profileID,
                                               stateDirectory: stateDir, capabilityFile: stateDir.appendingPathComponent("cap.json"))
        mailGrant = AgentMailGrant(chatID: chatID, socketURL: mailDir.appendingPathComponent("broker.sock"),
                                   capabilityFile: mailDir.appendingPathComponent("mail-cap.json"), allowWrites: true)
        chatDirectoryArgs = [resources.appendingPathComponent("ChatDirectoryRuntime/server.py").path,
                             "--root", root.path, "--language", "en"]
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    static func roleProfiles() -> [(name: String, profile: AgentPermissionProfile, scheduled: Bool)] {
        let project = Project(path: "/tmp/golden-project")
        let reader = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project)
        let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile(for: project)
        var editorNoBrowser = editor
        editorNoBrowser.browser = .off
        let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
        let developerAddOns = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project, addOns: [.userChrome, .mail])
        // Routine operator enforced under external boundary (`audit = false`, `scheduled = true`).
        var routine = AgentRoleCatalog.preset(AgentRoleID.routineOperator).profile(for: project)
        routine.audit = false
        return [
            ("reader", reader, false),
            ("editor", editor, false),
            ("editor+browser-off", editorNoBrowser, false),
            ("developer", developer, false),
            ("developer+addons", developerAddOns, false),
            ("routine-operator", routine, true),
            ("routine-operator+connectors", ManagedJob.applyingRemoteConnectors(true, to: routine), true)
        ]
    }
}

private func parseClaudeMCP(_ args: [String]) throws -> (servers: [String: JSONValue], allowedTools: [String]) {
    let configIndex = try #require(args.firstIndex(of: "--mcp-config"))
    let json = try JSONDecoder().decode(JSONValue.self, from: Data(args[configIndex + 1].utf8))
    let servers = json["mcpServers"].object
    let allowed: [String]
    if let allowedIndex = args.firstIndex(of: "--allowedTools") {
        allowed = args[allowedIndex + 1].split(separator: ",").map(String.init)
    } else {
        allowed = []
    }
    return (servers, allowed)
}

@Test func mcpGoldenClaudeDescriptorsAcrossAllRoles() throws {
    let fixture = try MCPGoldenFixture()
    defer { fixture.cleanup() }
    let browserScript = fixture.resources.appendingPathComponent("BrowserRuntime/server.py").path
    let userChromeScript = fixture.resources.appendingPathComponent("UserChromeRuntime/server.py").path
    let mailScript = fixture.resources.appendingPathComponent("MailRuntime/server.py").path

    for entry in MCPGoldenFixture.roleProfiles() {
        let policy = ClaudeLaunchPolicy(entry.profile, scheduled: entry.scheduled, userChromeEnabled: true, boundary: false)
        let browserArgs = BrowserEnvironmentStore.serverArguments(
            resources: fixture.resources, root: fixture.browserRoot, environment: fixture.environmentID,
            grant: fixture.browserGrant, policy: BrowserLaunchPolicy(entry.profile, scheduled: entry.scheduled)
        )
        let chromeArgs = policy.userChrome ? ClaudeIntegration.userChromeServer(resources: fixture.resources, grant: fixture.userChromeGrant) : nil
        let mailArgs = policy.connectors ? MailBroker.serverArguments(resources: fixture.resources, grant: fixture.mailGrant) : nil
        let chats = entry.scheduled ? nil : fixture.chatDirectoryArgs

        let cliArgs = try ClaudeIntegration.arguments(
            id: "session-golden", resumed: false, permissions: entry.profile, model: "claude-sonnet-4-6",
            effort: nil, chatDirectory: chats, scheduled: entry.scheduled, browserServer: browserArgs,
            userChrome: true, userChromeServer: chromeArgs, mailServer: mailArgs
        )
        let parsed = try parseClaudeMCP(cliArgs)

        let expectedNames: Set<String>
        let expectedAllowed: [String]
        switch entry.name {
        case "reader":
            expectedNames = ["switchboard_browser", "switchboard_chats", "switchboard_mail"]
            expectedAllowed = ["mcp__switchboard_browser", "mcp__switchboard_chats"]
        case "editor":
            expectedNames = ["switchboard_browser", "switchboard_chats"]
            expectedAllowed = ["mcp__switchboard_browser", "mcp__switchboard_chats"]
        case "editor+browser-off":
            expectedNames = ["switchboard_chats"]
            expectedAllowed = ["mcp__switchboard_chats"]
        case "developer":
            expectedNames = ["switchboard_browser", "switchboard_chats"]
            expectedAllowed = ["mcp__switchboard_browser", "mcp__switchboard_chats"]
        case "developer+addons":
            expectedNames = ["switchboard_browser", "switchboard_chats", "switchboard_user_chrome", "switchboard_mail"]
            expectedAllowed = ["mcp__switchboard_browser", "mcp__switchboard_chats"]
        case "routine-operator":
            expectedNames = ["switchboard_browser"]
            expectedAllowed = ["mcp__switchboard_browser"]
        case "routine-operator+connectors":
            expectedNames = ["switchboard_browser", "switchboard_mail"]
            expectedAllowed = ["mcp__switchboard_browser"]
        default:
            Issue.record("Unexpected role \(entry.name)"); continue
        }

        #expect(Set(parsed.servers.keys) == expectedNames, "Claude servers mismatch for \(entry.name)")
        #expect(parsed.allowedTools == expectedAllowed, "Claude allowedTools mismatch for \(entry.name)")

        for (name, def) in parsed.servers {
            #expect(def["type"] == .string("stdio"), "\(entry.name)/\(name) type")
            #expect(def["command"] == .string("/usr/bin/python3"), "\(entry.name)/\(name) command")
        }
        if let browser = parsed.servers["switchboard_browser"] {
            #expect(browser["args"].array.first == .string(browserScript))
        }
        if let chatsDef = parsed.servers["switchboard_chats"] {
            #expect(chatsDef["args"].array.compactMap(\.string) == ["-I"] + fixture.chatDirectoryArgs)
        }
        if let chrome = parsed.servers["switchboard_user_chrome"] {
            #expect(chrome["args"].array.compactMap(\.string) == [
                "-I", userChromeScript, "mcp", "--state-dir", fixture.stateDir.path,
                "--chat-id", fixture.chatID, "--profile-id", fixture.profileID,
                "--capability-file", fixture.userChromeGrant.capabilityFile.path
            ])
        }
        if let mail = parsed.servers["switchboard_mail"] {
            #expect(mail["args"].array.compactMap(\.string) == [
                "-I", mailScript, "--socket", fixture.mailGrant.socketURL.path,
                "--capability-file", fixture.mailGrant.capabilityFile.path, "--allow-writes"
            ])
        }
    }
}

@Test func mcpGoldenCodexDescriptorsAcrossAllRoles() throws {
    let fixture = try MCPGoldenFixture()
    defer { fixture.cleanup() }
    let browserScript = fixture.resources.appendingPathComponent("BrowserRuntime/server.py").path
    let userChromeScript = fixture.resources.appendingPathComponent("UserChromeRuntime/server.py").path
    let mailScript = fixture.resources.appendingPathComponent("MailRuntime/server.py").path

    for entry in MCPGoldenFixture.roleProfiles() {
        let rawBrowser = try BrowserConfiguration.threadConfiguration(
            resources: fixture.resources, root: fixture.browserRoot, environment: fixture.environmentID,
            grant: fixture.browserGrant, policy: BrowserLaunchPolicy(entry.profile, scheduled: entry.scheduled)
        )
        var config = entry.profile.codexThreadConfiguration(browser: rawBrowser)
        let chats = entry.scheduled ? nil : fixture.chatDirectoryArgs
        config = CodexClient.chatDirectoryConfiguration(config, arguments: chats)
        var merged = config.object
        let chromeConfig = try UserChromeConfiguration.configuration(
            enabled: true, permissions: entry.profile, scheduled: entry.scheduled,
            resources: fixture.resources, grant: fixture.userChromeGrant
        )
        merged.merge(chromeConfig.object) { _, new in new }
        let mailArgs = entry.profile.effective.connectors != .off
            ? MailBroker.serverArguments(resources: fixture.resources, grant: fixture.mailGrant)
            : nil
        merged["mcp_servers.switchboard_mail"] = .object([
            "command": .string(mailArgs != nil ? "/usr/bin/python3" : "/usr/bin/false"),
            "args": .array((mailArgs ?? []).map(JSONValue.string)),
            "enabled": .bool(mailArgs != nil), "required": .bool(false), "tool_timeout_sec": .number(60)
        ])

        let browserEnabled = entry.name != "editor+browser-off"
        let chatsEnabled = !entry.scheduled
        let chromeEnabled = entry.name == "developer+addons"
        let mailEnabled = ["reader", "developer+addons", "routine-operator+connectors"].contains(entry.name)

        let browser = try #require(merged["mcp_servers.switchboard_browser"])
        #expect(browser["enabled"] == .bool(browserEnabled), "Codex browser enabled for \(entry.name)")
        #expect(browser["required"] == .bool(browserEnabled), "Codex browser required for \(entry.name)")
        if browserEnabled {
            #expect(browser["command"] == .string("/usr/bin/python3"))
            #expect(browser["args"].array.first == .string(browserScript))
            #expect(browser["startup_timeout_sec"] == .number(30))
            #expect(browser["tool_timeout_sec"] == .number(90))
        }

        let chatsDef = try #require(merged["mcp_servers.switchboard_chats"])
        #expect(chatsDef["enabled"] == .bool(chatsEnabled), "Codex chats enabled for \(entry.name)")
        #expect(chatsDef["required"] == .bool(chatsEnabled), "Codex chats required for \(entry.name)")
        #expect(chatsDef["command"] == .string(chatsEnabled ? "/usr/bin/python3" : "/usr/bin/false"))
        #expect(chatsDef["tool_timeout_sec"] == .number(90))
        if chatsEnabled {
            #expect(chatsDef["args"].array.compactMap(\.string) == ["-I"] + fixture.chatDirectoryArgs)
            #expect(merged["mcp_servers.switchboard_diagnostics"]?["enabled"] == .bool(false))
        }

        let chrome = try #require(merged["mcp_servers.switchboard_user_chrome"])
        #expect(chrome["enabled"] == .bool(chromeEnabled), "Codex userChrome enabled for \(entry.name)")
        #expect(chrome["required"] == .bool(chromeEnabled), "Codex userChrome required for \(entry.name)")
        #expect(chrome["command"] == .string(chromeEnabled ? "/usr/bin/python3" : "/usr/bin/false"))
        if chromeEnabled {
            #expect(chrome["args"].array.compactMap(\.string) == [
                "-I", userChromeScript, "mcp", "--state-dir", fixture.stateDir.path,
                "--chat-id", fixture.chatID, "--profile-id", fixture.profileID,
                "--capability-file", fixture.userChromeGrant.capabilityFile.path
            ])
            #expect(chrome["startup_timeout_sec"] == .number(30))
            #expect(chrome["tool_timeout_sec"] == .number(90))
        }

        let mail = try #require(merged["mcp_servers.switchboard_mail"])
        #expect(mail["enabled"] == .bool(mailEnabled), "Codex mail enabled for \(entry.name)")
        #expect(mail["required"] == .bool(false), "Codex mail required for \(entry.name)")
        #expect(mail["command"] == .string(mailEnabled ? "/usr/bin/python3" : "/usr/bin/false"))
        #expect(mail["tool_timeout_sec"] == .number(60))
        if mailEnabled {
            #expect(mail["args"].array.compactMap(\.string) == [
                "-I", mailScript, "--socket", fixture.mailGrant.socketURL.path,
                "--capability-file", fixture.mailGrant.capabilityFile.path, "--allow-writes"
            ])
        }
    }
}

@Test func mcpGoldenACPDescriptorsAcrossAllRoles() throws {
    let fixture = try MCPGoldenFixture()
    defer { fixture.cleanup() }
    let browserScript = fixture.resources.appendingPathComponent("BrowserRuntime/server.py").path
    let userChromeScript = fixture.resources.appendingPathComponent("UserChromeRuntime/server.py").path
    let mailScript = fixture.resources.appendingPathComponent("MailRuntime/server.py").path
    let obsBudget = String(BrowserGuidance.antigravityObservationBudgetBytes)

    for entry in MCPGoldenFixture.roleProfiles() {
        var rawServers: [String: ExternalSandboxServer] = [:]
        if let browser = ACPIntegration.browserServer(
            resources: fixture.resources, root: fixture.browserRoot,
            permissions: entry.profile, scheduled: entry.scheduled, grant: fixture.browserGrant
        ) {
            rawServers[ACPIntegration.browserServerName] = browser
        }
        if let chrome = ACPIntegration.userChromeServer(
            enabled: true, permissions: entry.profile, scheduled: entry.scheduled,
            resources: fixture.resources, grant: fixture.userChromeGrant
        ) {
            rawServers[ACPIntegration.userChromeServerName] = chrome
        }
        if let mail = ACPIntegration.mailServer(
            permissions: entry.profile, resources: fixture.resources, grant: fixture.mailGrant
        ) {
            rawServers[MailBroker.serverName] = mail
        }
        let chats = entry.scheduled ? nil : fixture.chatDirectoryArgs
        if let chatServer = ACPIntegration.chatDirectoryServer(arguments: chats) {
            rawServers[ChatDirectory.serverName] = chatServer
        }

        let encoded = try ACPIntegration.mcpServers(servers: rawServers, projectServers: [], plan: nil)
        let encodedNames: [String] = encoded.map { server in
            switch server {
            case .stdio(let name, _, _, _): return name
            case .http(let name, _, _): return name
            }
        }
        let byName: [String: (command: String, args: [String])] = Dictionary(uniqueKeysWithValues: encoded.compactMap { server in
            guard case .stdio(let name, let command, let args, _) = server else { return nil }
            return (name, (command, args))
        })

        let expectedNames: [String]
        switch entry.name {
        case "reader":
            expectedNames = ["switchboard_browser", "switchboard_chats", "switchboard_mail"]
        case "editor":
            expectedNames = ["switchboard_browser", "switchboard_chats"]
        case "editor+browser-off":
            expectedNames = ["switchboard_chats"]
        case "developer":
            expectedNames = ["switchboard_browser", "switchboard_chats"]
        case "developer+addons":
            expectedNames = ["switchboard_browser", "switchboard_chats", "switchboard_mail", "switchboard_user_chrome"]
        case "routine-operator":
            expectedNames = ["switchboard_browser"]
        case "routine-operator+connectors":
            expectedNames = ["switchboard_browser", "switchboard_mail"]
        default:
            Issue.record("Unexpected role \(entry.name)"); continue
        }

        #expect(encodedNames == expectedNames, "ACP servers order/set mismatch for \(entry.name)")
        for (name, spec) in byName {
            #expect(spec.command == "/usr/bin/python3", "ACP \(entry.name)/\(name) command")
        }
        if let browser = byName["switchboard_browser"] {
            #expect(browser.args.first == browserScript)
        }
        if let chatSpec = byName["switchboard_chats"] {
            #expect(chatSpec.args == ["-I"] + fixture.chatDirectoryArgs + ["--max-observation-bytes", obsBudget])
        }
        if let chrome = byName["switchboard_user_chrome"] {
            #expect(chrome.args == [
                "-I", userChromeScript, "mcp", "--state-dir", fixture.stateDir.path,
                "--chat-id", fixture.chatID, "--profile-id", fixture.profileID,
                "--capability-file", fixture.userChromeGrant.capabilityFile.path,
                "--max-observation-bytes", obsBudget
            ])
        }
        if let mail = byName["switchboard_mail"] {
            #expect(mail.args == [
                "-I", mailScript, "--socket", fixture.mailGrant.socketURL.path,
                "--capability-file", fixture.mailGrant.capabilityFile.path, "--allow-writes"
            ])
        }
    }
}
