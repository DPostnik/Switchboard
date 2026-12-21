import Foundation
import Testing
import AgentContract
@testable import ContextCore
@testable import ClaudeAdapter

private func preset(_ id: String) -> AgentRole { AgentRoleCatalog.preset(id) }

@Test func roleAddOnsWidenOnlyWhatTheyName() {
    let project = Project(path: "/tmp/addons")
    let developer = preset(AgentRoleID.developer).profile(for: project)
    let mail = preset(AgentRoleID.developer).profile(for: project, addOns: [.mail])
    #expect(developer.connectors == .off && mail.connectors == .askWrites)
    var rest = mail; rest.connectors = developer.connectors
    #expect(rest == developer)
    let chrome = preset(AgentRoleID.developer).profile(for: project, addOns: [.userChrome])
    #expect(chrome.browser == .appAndUserChrome && chrome.connectors == .off)
    // A role that already allows more keeps it; audit roles still apply add-ons so enforcing adapters (`running(_:)`) honor them.
    #expect(preset(AgentRoleID.fullOperator).profile(for: project, addOns: [.mail]).connectors == .all)
    let routineBase = preset(AgentRoleID.routineOperator).profile(for: project)
    let routineWidened = preset(AgentRoleID.routineOperator).profile(for: project, addOns: [.mail, .userChrome])
    #expect(routineWidened.audit && routineWidened.browser == .appAndUserChrome && routineWidened.connectors == .askWrites)
    var routineRest = routineWidened
    routineRest.browser = routineBase.browser
    routineRest.connectors = routineBase.connectors
    #expect(routineRest == routineBase)
    // Enforcing adapters clear `audit` via `running(_:)`, keeping the add-ons for interactive chats while scheduled runs stay closed.
    let enforced = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true).running(routineWidened)
    #expect(!enforced.audit && enforced.effective.browser == .appAndUserChrome && enforced.effective.connectors == .askWrites)
    let grant = AgentUserChromeGrant(chatID: "c", profileID: UUID().uuidString,
                                     stateDirectory: URL(fileURLWithPath: "/tmp/uc"),
                                     capabilityFile: URL(fileURLWithPath: "/tmp/uc/cap.json"))
    #expect(SwitchboardMCPServers.userChromeAllowed(enabled: true, permissions: enforced, scheduled: false, grant: grant))
    #expect(!SwitchboardMCPServers.userChromeAllowed(enabled: true, permissions: enforced, scheduled: true, grant: grant))
    let enforcedBase = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true).running(routineBase)
    #expect(!SwitchboardMCPServers.userChromeAllowed(enabled: true, permissions: enforcedBase, scheduled: false, grant: grant))
}

@Test func chatAddOnsFollowTheProjectUntilTheChatPicksItsOwn() {
    var project = Project(path: "/tmp/addons")
    project.chatRoleAddOns = ["mail", "future-add-on"]
    var chat = Chat(id: "c", projectID: project.id, title: "t", model: "m")
    #expect(chat.resolvedAddOns(in: project) == [.mail])
    chat.roleAddOns = []
    #expect(chat.resolvedAddOns(in: project).isEmpty)
    chat.roleAddOns = ["userChrome"]
    #expect(chat.resolvedAddOns(in: project) == [.userChrome])
}

@Test func claudeChromeAddOnLaunchesTheUsersChromeWithoutConnectors() throws {
    let project = Project(path: "/tmp/addons")
    let profile = preset(AgentRoleID.developer).profile(for: project, addOns: [.userChrome])
    let server = ["-I", "/app/UserChromeRuntime/server.py", "mcp", "--chat-id", "c"]
    let arguments = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: profile, model: "", effort: nil,
                                                    userChrome: true, userChromeServer: server)
    #expect(!arguments.contains("--chrome") && arguments.contains("--strict-mcp-config"))
    // `--safe-mode` would drop the Chrome server.
    #expect(!arguments.contains("--safe-mode"))
    #expect(arguments.contains("--mcp-config"))
    // Off in Settings, or in a scheduled run, the add-on adds nothing.
    let off = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: profile, model: "", effort: nil,
                                              userChrome: false, userChromeServer: server)
    #expect(!off.contains("--chrome") && off.contains("--safe-mode"))
    let scheduled = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: profile, model: "", effort: nil,
                                                    scheduled: true, userChrome: true, userChromeServer: server)
    #expect(!scheduled.contains("--chrome") && scheduled.contains("--safe-mode"))
}

@Test func claudeChromeAddOnAlwaysUsesTheAppsOwnChromeServer() throws {
    let project = Project(path: "/tmp/addons")
    let profile = preset(AgentRoleID.developer).profile(for: project, addOns: [.userChrome])
    let server = ["-I", "/app/UserChromeRuntime/server.py", "mcp", "--chat-id", "c"]
    func arguments(boundary: Bool, server: [String]?, scheduled: Bool = false, enabled: Bool = true) throws -> [String] {
        try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: profile, model: "", effort: nil, scheduled: scheduled,
                                        userChrome: enabled, userChromeServer: server, boundary: boundary)
    }
    func servers(_ arguments: [String]) throws -> JSONValue {
        let config = try #require(arguments.firstIndex(of: "--mcp-config").map { arguments[$0 + 1] })
        return try JSONDecoder().decode(JSONValue.self, from: Data(config.utf8))["mcpServers"]
    }
    func prompt(_ arguments: [String]) -> String { arguments.firstIndex(of: "--append-system-prompt").map { arguments[$0 + 1] } ?? "" }
    // Both under and outside the boundary: the app's server, never legacy `--chrome`, guidance for `switchboard_user_chrome`.
    for boundary in [true, false] {
        let args = try arguments(boundary: boundary, server: server)
        #expect(!args.contains("--chrome") && !args.contains("--safe-mode") && args.contains("--strict-mcp-config"))
        #expect(try servers(args)[ClaudeIntegration.userChromeServerName]["args"].array.compactMap(\.string) == server)
        #expect(try servers(args)[ClaudeIntegration.userChromeServerName]["command"].string == "/usr/bin/python3")
        #expect(!args.contains("--allowedTools"))
        #expect(prompt(args).contains("switchboard_user_chrome_list") && !prompt(args).contains("mcp__claude-in-chrome__"))
    }
    // Negative: off in Settings, scheduled, or without a server grant attaches nothing.
    for quiet in [try arguments(boundary: true, server: server, enabled: false),
                  try arguments(boundary: true, server: server, scheduled: true),
                  try arguments(boundary: true, server: nil)] {
        #expect(!quiet.contains("--chrome"))
        #expect(try servers(quiet)[ClaudeIntegration.userChromeServerName] == .null)
        #expect(!prompt(quiet).contains("switchboard_user_chrome"))
    }
    // The role answers only the app's user Chrome server, never legacy claude-in-chrome.
    let policy = ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: true, boundary: true)
    #expect(policy.permits(tool: "mcp__switchboard_user_chrome__switchboard_user_chrome_open"))
    #expect(!policy.permits(tool: "mcp__claude-in-chrome__navigate"))
    let plain = ClaudeLaunchPolicy(preset(AgentRoleID.developer).profile(for: project), scheduled: false, userChromeEnabled: true, boundary: true)
    #expect(!plain.permits(tool: "mcp__switchboard_user_chrome__switchboard_user_chrome_open"))
    #expect(ClaudeIntegration.capability(tool: "mcp__switchboard_user_chrome__switchboard_user_chrome_read", input: .null, cwd: nil) == .browser)
    for language in [AppLanguage.russian, .english] {
        let text = BrowserGuidance.userChrome(style: .standard, language: language)
        #expect(text.contains("switchboard_user_chrome_list") && text.contains("leaseId") && text.contains("switchboard_browser"))
        // The extension's newer tools: coordinate clicks, zoom, focused typing, form values, frames, button/coordinate uploads, compact modes.
        #expect(["triple_click", "x,y", "clip", "set_value", "waitSeconds", "frameId", "cmd+a", "switchboard_user_chrome_upload", "Upload resume", "controlsOffset", "actionId"].allSatisfy { text.contains($0) })
        #expect(!text.contains("media_"))
    }
}

@Test func claudeMailAddOnLoadsConnectorsWithWritesAsked() throws {
    let project = Project(path: "/tmp/addons")
    let profile = preset(AgentRoleID.developer).profile(for: project, addOns: [.mail])
    let arguments = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: profile, model: "", effort: nil)
    #expect(!arguments.contains("--strict-mcp-config"))
    let policy = ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: false)
    #expect(policy.permits(tool: "mcp__claude_ai_Gmail__search_threads"))
    #expect(policy.allowRules.contains("mcp__claude_ai_*"))
    #expect(policy.askRules.contains { ClaudeToolRule.matches("mcp__claude_ai_Gmail__send_message", $0) })
}
