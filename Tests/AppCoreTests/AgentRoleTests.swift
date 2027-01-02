import Foundation
import Testing
import SQLite3
import AgentContract
@testable import AppCore
@testable import CodexAdapter
@testable import ClaudeAdapter

private let catalog = AgentRoleCatalog()
private func preset(_ id: String) -> AgentRole { AgentRoleCatalog.preset(id) }
private func project(_ path: String = "/tmp/roles-project", extraRoots: [AgentPermissionProfile.Root] = [], cookieSites: [String] = []) -> Project {
    var project = Project(path: path); project.extraRoots = extraRoots; project.cookieSites = cookieSites; return project
}
private func claudeArguments(_ role: AgentRole, scheduled: Bool = false, agents: String? = nil, browser: Bool = false, userChrome: Bool = true, project: Project = project()) throws -> [String] {
    try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: role.profile(for: project), model: "", effort: nil,
                                    scheduled: scheduled, projectAgents: agents, browserServer: browser ? ["server.py"] : nil, userChrome: userChrome)
}
private func value(after flag: String, in args: [String]) -> String? {
    args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
}
private func settings(_ args: [String]) throws -> JSONValue {
    guard let raw = value(after: "--settings", in: args) else { return .null }
    return try JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8))
}

// MARK: - Catalog and migration

@Test func rolePresetsCoverThePlanAndRankByReach() {
    #expect(catalog.all.map(\.id) == [AgentRoleID.reader, AgentRoleID.editor, AgentRoleID.developer, AgentRoleID.routineOperator, AgentRoleID.fullOperator])
    #expect(preset(AgentRoleID.editor).profile == .workspace())
    #expect(preset(AgentRoleID.fullOperator).profile == .unrestricted)
    #expect(preset(AgentRoleID.routineOperator).profile.audit && preset(AgentRoleID.routineOperator).profile.effective == .unrestricted)
    #expect(preset(AgentRoleID.reader).rank < preset(AgentRoleID.editor).rank && preset(AgentRoleID.developer).rank < preset(AgentRoleID.fullOperator).rank)
    #expect(catalog.scheduled.map(\.id).contains(AgentRoleID.fullOperator) == false)
    #expect(preset(AgentRoleID.editor).legacyAccessMode == .standard && preset(AgentRoleID.fullOperator).legacyAccessMode == .fullAccess)
    #expect(preset(AgentRoleID.routineOperator).legacyAccessMode == .fullAccess) // audit mode runs unrestricted today
    for role in catalog.all { #expect(!role.title(language: .russian).isEmpty && !role.title(language: .english).isEmpty && role.summary(language: .russian) != role.summary(language: .english)) }
}

@Test func roleResolutionFillsProjectRootsAndCookieSitesNeverFromTheAgent() {
    let project = project(extraRoots: [.init(path: "/Users/me/data", writable: true), .init(path: "relative/path", writable: true)], cookieSites: ["LinkedIn.com"])
    let developer = preset(AgentRoleID.developer).profile(for: project)
    #expect(developer.extraRoots == [.init(path: "/Users/me/data", writable: true)])
    let routine = preset(AgentRoleID.routineOperator).profile(for: project)
    #expect(routine.cookieImport == .sites(["linkedin.com"]))
    #expect(preset(AgentRoleID.reader).profile(for: project).extraRoots.isEmpty && preset(AgentRoleID.editor).profile(for: project).extraRoots.isEmpty)
    #expect(preset(AgentRoleID.fullOperator).profile(for: project) == .unrestricted)
}

@Test(arguments: [AgentRoleID.autonomyFixWorker, AgentRoleID.autonomyBatchIntegrator, AgentRoleID.autonomyVideoGuideWorker]) func theWorkerRolesAreInternalAndNarrowerThanTheDeveloper(id: String) throws {
    let role = try #require(catalog.role(id)), developer = preset(AgentRoleID.developer).profile
    #expect(role == AgentRoleCatalog.internalRole(id) && role.legacyAccessMode == .standard && !role.acceptsExtraRoots)
    #expect(role.title(language: .russian) != role.title(language: .english) && role.summary(language: .russian) != role.summary(language: .english))
    for listed in [AgentRoleCatalog.presets, catalog.all, catalog.interactive, catalog.scheduled] { #expect(!listed.contains { $0.id == id }) }
    #expect(role.profile.commandInspection.ask == developer.commandInspection.ask && Set(role.profile.commandInspection.deny).isSuperset(of: developer.commandInspection.deny))

    // Everything the user granted to the project for attended work stays out.
    var project = project("/tmp/fix-worker", extraRoots: [.init(path: "/Users/me/data", writable: true)], cookieSites: ["example.com"])
    project.accessPresets = ["github", "swift", "apple-signing", "docker"]; project.commandSandbox = false
    project.sandboxCommands = ["/opt/homebrew/bin/gh pr", "git", "git push origin", "codesign", "zsh scripts/test.sh"]
    project.keychainItems = [.init(service: "service")]; project.allowedDomains = ["example.com"]; project.mcpServers = ["server": "fingerprint"]
    project.proxyCredentials = [.init(name: "api", upstream: "https://api.example.com", keychainService: "service", envVar: "API_TOKEN")]
    let profile = role.profile(for: project, addOns: Set(RoleAddOn.allCases), sharedRoots: [.init(path: "/Users/me/shared", writable: true)])
    #expect(profile == role.profile(for: project))
    #expect(profile.filesystem == .project(extraRoots: []) && profile.shell == .on && profile.projectWrites == .silent && profile.approvals == .ask)
    #expect(!profile.network && !profile.webSearch && profile.browser == .off && profile.connectors == .off && profile.cookieImport == .none)
    #expect(profile.mcpServers == nil && profile.allowedDomains == nil && profile.developmentEnvFiles == nil && profile.subagentRole == nil)
    let sandbox = try #require(profile.commandSandbox)
    #expect(sandbox.unsandboxed == AccessPresetCatalog.baseUnsandboxed + ["swift build", "swift test", "swift run", "swift package", "xcodebuild", "zsh scripts/test.sh"])
    #expect(sandbox.keychainItems == nil && sandbox.proxyCredentials == nil && sandbox.unixSockets == nil)
    #expect(!(sandbox.read + sandbox.write).contains { $0.contains("/Users/me") || $0.contains(".gitconfig") || $0.contains("Provisioning") })
    // The external boundary takes it with the provider's own hosts only.
    #expect(ExternalSandboxPlanner.eligibility(profile, modelDomains: ["api.example.com"]) == nil && ExternalSandboxPlanner.eligibility(profile) == .networkOff)

    func inspect(_ command: String) -> AgentCommandPolicy.CommandRestriction { AgentCommandPolicy.inspectRestriction(command: command, profile: profile, cwd: project.path, boundary: true) }
    for command in ["swift test --disable-sandbox", "swift build --disable-sandbox", "zsh scripts/test.sh --filter A", "git diff", "git commit -m x"] { #expect(inspect(command) == .allow, "\(command)") }
    for command in ["git push", "git push origin main", "gh pr create", "codesign -s - x", "security dump-keychain", "launchctl list", "sudo ls", "defaults write a b c", "diskutil list", "osascript -e x"] {
        guard case .deny = inspect(command) else { Issue.record("Not denied: \(command)"); continue }
    }
    #expect(inspect("git reset --hard") == .ask && inspect("curl https://example.com") == .network("curl"))
}

@Test func onlyTheThreeCleanRolesHaveTheProfileOfTheFixWorker() {
    #expect(AgentRoleID.autonomyVideoGuideWorker == "autonomy-video-guide-worker")
    let clean = (AgentRoleCatalog.presets + AgentRoleCatalog.internalRoles).map(\.id).filter(AgentRoleID.hasFixWorkerProfile)
    #expect(clean == [AgentRoleID.autonomyFixWorker, AgentRoleID.autonomyBatchIntegrator, AgentRoleID.autonomyVideoGuideWorker])
    #expect(!AgentRoleID.hasFixWorkerProfile(nil) && !AgentRoleID.hasFixWorkerProfile("autonomy-video-guide-worker-v2"))
    var open = project("/tmp/video-guide"); open.chatRoleID = AgentRoleID.fullOperator
    var chat = Chat(id: "a", projectID: open.id, title: "", model: ""); chat.roleID = AgentRoleID.autonomyVideoGuideWorker; chat.roleAddOns = RoleAddOn.allCases.map(\.rawValue)
    let access = chat.permissions(in: open, catalog: catalog, sharedRoots: [.init(path: "/Users/me/shared", writable: true)])
    #expect(!access.network && access.browser == .off && access.connectors == .off && access.extraRoots.isEmpty && access.commandSandbox?.unixSockets == nil)
}

@Test func anUnknownOrUnreadableInternalRoleStaysClosed() throws {
    let id = AgentRoleID.autonomyFixWorker, project = project()
    // A stored role cannot take the place of the internal one, and a wide or unreadable profile under its name grants nothing.
    var wide = preset(AgentRoleID.fullOperator); wide.id = id; wide.builtin = false
    #expect(AgentRoleCatalog(custom: [wide]).role(id) == AgentRoleCatalog.internalRole(id) && AgentRoleCatalog(custom: [wide]).all == catalog.all)
    var audited = try #require(AgentRoleCatalog.internalRole(id)); audited.profile.audit = true
    var unreadable = audited; unreadable.profile = AgentRole.unreadableProfile
    for role in [wide, audited, unreadable] { #expect(role.profile(for: project, addOns: Set(RoleAddOn.allCases)) == AgentRole.unreadableProfile) }

    var open = project; open.chatRoleID = AgentRoleID.fullOperator
    var chat = Chat(id: "a", projectID: open.id, title: "", model: ""); chat.inheritsProjectAccess = true; chat.accessMode = .fullAccess
    chat.roleID = "autonomy-fix-worker-v2"
    #expect(chat.resolvedRole(in: open, catalog: catalog).profile == AgentRole.unreadableProfile)
    chat.roleID = id
    #expect(chat.resolvedRole(in: open, catalog: catalog).id == id)
    // A deleted custom role still falls back to the project.
    chat.roleID = "deleted-custom"
    #expect(catalog.role("deleted-custom") == nil && chat.resolvedRole(in: open, catalog: catalog).id == AgentRoleID.fullOperator)
}

/// The mark is no `ChatAutonomyRoleKind`: a strict Reader could not resolve anything.
@Test func theIntegratorOfABatchWritesAndIsReadByOlderAndNewerBuilds() throws {
    struct OlderChat: Codable { var id: String; var roleID: String? }
    var project = project("/tmp/integrator"); project.chatRoleID = AgentRoleID.fullOperator
    var chat = Chat(id: "a", projectID: project.id, title: "", model: "")
    #expect(!chat.isBatchIntegrator && !chat.isUnattendedIntegrator)
    chat.roleID = AgentRoleID.autonomyBatchIntegrator; chat.batchIntegratorBatchID = "batch"; chat.roleAddOns = ["mail"]
    #expect(chat.isBatchIntegrator && chat.isUnattendedIntegrator && !chat.isStrictReader && !chat.isWakeupAudit && chat.autonomyRoleKind == nil)
    let access = chat.permissions(in: project, catalog: catalog, sharedRoots: [])
    #expect(access.projectWrites == .silent && access.shell == .on && access.commandSandbox != nil && access.connectors == .off && !access.network)
    let data = try JSONEncoder().encode(chat)
    #expect(try JSONDecoder().decode(Chat.self, from: data) == chat && JSONDecoder().decode(OlderChat.self, from: data).roleID == "autonomy-batch-integrator")
    var stored = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    stored["batchIntegratorBatchID"] = nil
    #expect(try !JSONDecoder().decode(Chat.self, from: JSONSerialization.data(withJSONObject: stored)).isBatchIntegrator)
    chat.userJoined = true
    #expect(chat.isBatchIntegrator && !chat.isUnattendedIntegrator)
}

/// A project with everything `autonomyNoSecrets` must take away.
private func grantedProject(role: String?) -> Project {
    var project = project("/tmp/no-secrets", extraRoots: [.init(path: "/Users/me/data", writable: true), .init(path: "/Users/me/docs", writable: false)], cookieSites: ["example.com"])
    project.chatRoleID = role; project.chatRoleAddOns = ["mail", "userChrome"]
    project.accessPresets = ["github", "swift", "apple-signing", "docker", "vercel"]; project.commandSandbox = false
    project.sandboxCommands = ["codesign", "/usr/bin/security find-generic-password", "docker compose", "vercel deploy", "zsh scripts/test.sh"]
    project.keychainItems = [.init(service: "service")]; project.allowedDomains = ["example.com"]; project.mcpServers = ["server": "fingerprint"]
    project.proxyCredentials = [.init(name: "api", upstream: "https://api.example.com", keychainService: "service", envVar: "API_TOKEN")]
    return project
}

@Test func theNoSecretsRoleNarrowsEveryProjectRoleAndNeverWidensIt() throws {
    let id = AgentRoleID.autonomyNoSecrets, role = try #require(catalog.role(id))
    #expect(role == AgentRoleCatalog.internalRole(id) && role.legacyAccessMode == .standard && !role.acceptsExtraRoots && id.hasPrefix(AgentRoleID.internalPrefix))
    #expect(role.title(language: .russian) != role.title(language: .english) && role.summary(language: .russian) != role.summary(language: .english))
    for listed in [AgentRoleCatalog.presets, catalog.all, catalog.interactive, catalog.scheduled] { #expect(!listed.contains { $0.id == id }) }

    var offline = preset(AgentRoleID.developer); offline.id = "offline"; offline.builtin = false
    offline.profile.network = false; offline.profile.webSearch = false; offline.profile.allowedDomains = ["stored.example.com"]
    var viewer = preset(AgentRoleID.developer); viewer.id = "viewer"; viewer.builtin = false; viewer.profile.filesystem = .readOnly
    // Shell off, but a stored sandbox with a secret.
    var stored = preset(AgentRoleID.editor); stored.id = "stored"; stored.builtin = false
    stored.profile.commandSandbox = .init(read: [], write: [], keychainItems: [.init(service: "service")])
    let catalog = AgentRoleCatalog(custom: [offline, viewer, stored])
    let shared = [AgentPermissionProfile.Root(path: "/Users/me/shared", writable: true)]

    for base in [preset(AgentRoleID.reader), preset(AgentRoleID.editor), preset(AgentRoleID.developer), offline, viewer, stored] {
        let project = grantedProject(role: base.id)
        let result = role.profile(for: project, addOns: Set(RoleAddOn.allCases), sharedRoots: shared, catalog: catalog)
        #expect(result == role.profile(for: project, catalog: catalog) && result != AgentRole.unreadableProfile, "\(base.id)")
        #expect(result.filesystem == (base.profile.filesystem == .readOnly ? .readOnly : .project(extraRoots: [])), "\(base.id)")
        #expect(result.shell == base.profile.shell && result.network == base.profile.network && result.webSearch == base.profile.webSearch, "\(base.id)")
        #expect(result.allowedDomains == (base.profile.network ? ["example.com"] : nil), "\(base.id)")
        #expect(result.approvals == base.profile.approvals && result.commandInspection == base.profile.commandInspection && result.scratch == base.profile.scratch, "\(base.id)")
        #expect(result.browser == .off && result.connectors == .off && result.cookieImport == .none && !result.audit, "\(base.id)")
        #expect(result.mcpServers == nil && result.developmentEnvFiles == nil && result.subagentRole == nil, "\(base.id)")
        #expect((result.commandSandbox != nil) == (base.profile.shell == .on), "\(base.id)")
        guard let sandbox = result.commandSandbox else { continue }
        #expect(sandbox.keychainItems == nil && sandbox.proxyCredentials == nil && sandbox.unixSockets == nil, "\(base.id)")
        #expect(!(sandbox.read + sandbox.write).contains { $0.contains("/Users/me") || $0.contains("Provisioning") || $0.contains("com.vercel.cli") }, "\(base.id)")
        #expect(sandbox.write.isEmpty == (base.profile.filesystem == .readOnly), "\(base.id)")
        // The GitHub set stays (user decision 2026-12-26), and so do the project's harmless commands.
        #expect(sandbox.unsandboxed.contains("gh") && sandbox.unsandboxed.contains("git push") && sandbox.unsandboxed.contains("zsh scripts/test.sh"), "\(base.id)")
        #expect(!sandbox.unsandboxed.contains { command in ["codesign", "security", "docker", "vercel"].contains { command.contains($0) } }, "\(base.id)")
    }
    // Without the GitHub set nothing adds it.
    var plain = grantedProject(role: AgentRoleID.developer); plain.accessPresets = ["swift"]
    #expect(role.profile(for: plain).commandSandbox?.unsandboxed.contains("gh") == false)

    // A chat resolves the project's custom role through the catalog of the app.
    let project = grantedProject(role: "offline")
    var chat = Chat(id: "a", projectID: project.id, title: "", model: ""); chat.roleID = id
    #expect(chat.permissions(in: project, catalog: catalog, sharedRoots: shared) == role.profile(for: project, catalog: catalog))
}

@Test func theNoSecretsRoleStaysClosedWithoutANarrowBase() throws {
    let role = try #require(AgentRoleCatalog.internalRole(AgentRoleID.autonomyNoSecrets))
    var wide = preset(AgentRoleID.fullOperator); wide.id = "wide"; wide.builtin = false
    var damaged = wide; damaged.id = "damaged"; damaged.profile = AgentRole.unreadableProfile
    let catalog = AgentRoleCatalog(custom: [wide, damaged])
    // The last three: a deleted custom role, and internal roles as a base.
    for base in [AgentRoleID.fullOperator, AgentRoleID.routineOperator, "wide", "damaged", "deleted-custom", AgentRoleID.autonomyNoSecrets, AgentRoleID.autonomyFixWorker] {
        #expect(role.profile(for: grantedProject(role: base), addOns: Set(RoleAddOn.allCases), catalog: catalog) == AgentRole.unreadableProfile, "\(base)")
        #expect(AgentRole.noSecretsStrippedSummary(for: grantedProject(role: base), catalog: catalog) == nil, "\(base)")
    }
    var legacy = grantedProject(role: nil); legacy.defaultChatAccessMode = .fullAccess
    #expect(role.profile(for: legacy) == AgentRole.unreadableProfile)
    // A caller that forgets the catalog gets a closed role, not the wider fallback.
    #expect(role.profile(for: grantedProject(role: "wide")) == AgentRole.unreadableProfile)

    var audited = role; audited.profile.audit = true
    var unrestricted = role; unrestricted.profile = .unrestricted
    var unreadable = role; unreadable.profile = AgentRole.unreadableProfile
    for broken in [audited, unrestricted, unreadable] { #expect(broken.profile(for: grantedProject(role: AgentRoleID.developer)) == AgentRole.unreadableProfile) }
}

@Test func theBacklogWorkerIsTheProjectRoleWithoutAWayToPushOrSign() throws {
    let id = AgentRoleID.autonomyBacklogWorker, role = try #require(catalog.role(id)), narrow = try #require(catalog.role(AgentRoleID.autonomyNoSecrets))
    #expect(role == AgentRoleCatalog.internalRole(id) && role.legacyAccessMode == .standard && !role.acceptsExtraRoots && id.hasPrefix(AgentRoleID.internalPrefix))
    #expect(role.title(language: .russian) != role.title(language: .english) && role.summary(language: .russian) != role.summary(language: .english))
    for listed in [AgentRoleCatalog.presets, catalog.all, catalog.interactive, catalog.scheduled] { #expect(!listed.contains { $0.id == id }) }
    let shared = [AgentPermissionProfile.Root(path: "/Users/me/shared", writable: true)]

    var project = grantedProject(role: AgentRoleID.developer)
    project.commandSandbox = true; project.sandboxCommands = ["/opt/homebrew/bin/gh pr", "git", "codesign", "zsh scripts/test.sh"]
    var open = project; open.keychainItems = nil; open.proxyCredentials = nil
    // Without secrets it keeps the project's folders, servers and .env files.
    let developer = preset(AgentRoleID.developer).profile(for: open), result = role.profile(for: open, addOns: Set(RoleAddOn.allCases), sharedRoots: shared)
    #expect(result == role.profile(for: open))
    var expected = developer
    expected.commandSandbox = result.commandSandbox; expected.commandInspection = result.commandInspection
    #expect(result == expected && result.connectors == .off && result.browser == .app)
    // With them it is the narrower role, whatever the kind of secret.
    for secret in [{ $0.proxyCredentials = nil }, { $0.keychainItems = nil }] as [(inout Project) -> Void] {
        var secretive = project; secret(&secretive)
        var closed = role.profile(for: secretive), base = narrow.profile(for: secretive)
        #expect(closed.commandSandbox?.keychainItems == nil && closed.commandSandbox?.proxyCredentials == nil && closed.commandSandbox?.unixSockets == nil)
        closed.commandSandbox = nil; closed.commandInspection = .init(); base.commandSandbox = nil; base.commandInspection = .init()
        #expect(closed == base && closed.extraRoots.isEmpty && closed.developmentEnvFiles == nil)
    }
    for (project, base) in [(open, developer), (project, narrow.profile(for: project))] {
        let profile = role.profile(for: project), sandbox = try #require(profile.commandSandbox), whole = try #require(base.commandSandbox)
        #expect(sandbox.unsandboxed == AccessPresetCatalog.baseUnsandboxed + ["swift build", "swift test", "swift run", "swift package", "xcodebuild", "zsh scripts/test.sh"])
        #expect(Set(sandbox.read).isSubset(of: whole.read) && Set(sandbox.write).isSubset(of: whole.write) && !sandbox.write.contains { $0.contains("Provisioning") })
        #expect(Set(profile.commandInspection.deny).isSuperset(of: base.commandInspection.deny) && profile.commandInspection.ask == base.commandInspection.ask)
        for command in ["git push origin main", "gh pr create", "codesign -s - x"] {
            guard case .deny = AgentCommandPolicy.inspectRestriction(command: command, profile: profile, cwd: project.path, boundary: true) else { Issue.record("Not denied: \(command)"); continue }
        }
        #expect(AgentCommandPolicy.inspectRestriction(command: "git commit -m x", profile: profile, cwd: project.path, boundary: true) == .allow)
    }
    // The rights of an add-on that a custom role includes go too.
    var wideBrowser = preset(AgentRoleID.developer); wideBrowser.id = "chrome"; wideBrowser.builtin = false
    wideBrowser.profile.browser = .appAndUserChrome; wideBrowser.profile.connectors = .askWrites
    open.chatRoleID = "chrome"
    let custom = role.profile(for: open, catalog: AgentRoleCatalog(custom: [wideBrowser]))
    #expect(custom.browser == .app && custom.connectors == .off && custom.shell == .on)
}

@Test(arguments: [AgentRoleID.autonomyBacklogWorker, AgentRoleID.autonomyBacklogWorkerOffline]) func theBacklogWorkersStayClosedWithoutASandboxedBaseRole(id: String) throws {
    let role = try #require(AgentRoleCatalog.internalRole(id))
    func changed(_ id: String, _ change: (inout AgentRole) -> Void) -> AgentRole { var role = preset(AgentRoleID.developer); role.id = id; role.builtin = false; change(&role); return role }
    let catalog = AgentRoleCatalog(custom: [changed("wide") { $0.profile = .unrestricted }, changed("audited") { $0.profile.audit = true }, changed("damaged") { $0.profile = AgentRole.unreadableProfile },
                                            changed("viewer") { $0.profile.filesystem = .readOnly }, changed("mute") { $0.profile.shell = .off }])
    for secrets in [false, true] {
        for base in [AgentRoleID.fullOperator, AgentRoleID.routineOperator, AgentRoleID.reader, "wide", "audited", "damaged", "viewer", "mute", "deleted-custom",
                     AgentRoleID.autonomyFixWorker, AgentRoleID.autonomyNoSecrets, id] {
            var project = grantedProject(role: base); project.commandSandbox = nil
            if !secrets { project.keychainItems = nil; project.proxyCredentials = nil }
            #expect(role.profile(for: project, addOns: Set(RoleAddOn.allCases), catalog: catalog) == AgentRole.unreadableProfile, "\(base)")
        }
        var unsandboxed = grantedProject(role: AgentRoleID.developer)
        if !secrets { unsandboxed.keychainItems = nil; unsandboxed.proxyCredentials = nil }
        #expect(unsandboxed.commandSandbox == false && role.profile(for: unsandboxed) == AgentRole.unreadableProfile)
        unsandboxed.commandSandbox = nil
        #expect(role.profile(for: unsandboxed) != AgentRole.unreadableProfile)
        for broken in [changed(id) { $0.profile = .unrestricted }, changed(id) { $0.profile.audit = true }, changed(id) { $0.profile = AgentRole.unreadableProfile }] {
            #expect(broken.profile(for: unsandboxed) == AgentRole.unreadableProfile)
        }
    }
}

@Test func onlyTheTwoBacklogWorkersAreAutonomousBacklogWorkers() {
    #expect(AgentRoleID.isAutonomousBacklogWorker("autonomy-backlog-worker") && AgentRoleID.isAutonomousBacklogWorker("autonomy-backlog-worker-offline"))
    let others = (AgentRoleCatalog.presets + AgentRoleCatalog.internalRoles).map(\.id).filter { ![AgentRoleID.autonomyBacklogWorker, AgentRoleID.autonomyBacklogWorkerOffline].contains($0) }
    for id in others + ["", "autonomy-backlog-worker-of-a-newer-build"] { #expect(!AgentRoleID.isAutonomousBacklogWorker(id), "\(id)") }
    #expect(!AgentRoleID.isAutonomousBacklogWorker(nil))
}

@Test func theOfflineBacklogWorkerKeepsOnlyTheProjectFolderAndItsCommands() throws {
    let id = AgentRoleID.autonomyBacklogWorkerOffline, role = try #require(catalog.role(id))
    #expect(role == AgentRoleCatalog.internalRole(id) && role.legacyAccessMode == .standard && !role.acceptsExtraRoots && id.hasPrefix(AgentRoleID.internalPrefix))
    #expect(role.title(language: .russian) != role.title(language: .english) && role.summary(language: .russian) != role.summary(language: .english))
    for listed in [AgentRoleCatalog.presets, catalog.all, catalog.interactive, catalog.scheduled] { #expect(!listed.contains { $0.id == id }) }
    let shared = [AgentPermissionProfile.Root(path: "/Users/me/shared", writable: true)]

    // A custom role with every channel open, also in its stored profile.
    var open = preset(AgentRoleID.developer); open.id = "open"; open.builtin = false
    open.profile.browser = .appAndUserChrome; open.profile.connectors = .all; open.profile.allowedDomains = ["stored.example.com"]
    open.profile.mcpServers = ["stored": "fingerprint"]; open.profile.commandInspection = .init(deny: ["make deploy"], ask: ["make clean"])
    open.profile.commandSandbox = .init(read: ["/stored"], write: ["/stored"], keychainItems: [.init(service: "service")], sshTargets: [sshTarget])
    let catalog = AgentRoleCatalog(custom: [open])
    for base in [preset(AgentRoleID.developer), open] {
        for secrets in [false, true] {
            var project = grantedProject(role: base.id)
            project.commandSandbox = true; project.sshTargets = [sshTarget]
            project.sandboxCommands = (project.sandboxCommands ?? []) + ["/opt/homebrew/bin/gh pr", "git", "docker", "vercel"]
            if !secrets { project.keychainItems = nil; project.proxyCredentials = nil }
            // The project does grant these channels to its own role, so their absence below means something.
            let own = base.profile(for: project, addOns: Set(RoleAddOn.allCases), sharedRoots: shared, catalog: catalog), ownSandbox = try #require(own.commandSandbox)
            #expect(own.network && own.webSearch && own.allowedDomains == ["example.com"] && own.extraRoots.count == 3 && own.browser == .appAndUserChrome)
            #expect(own.connectors != .off && own.cookieImport == .any && own.mcpServers != nil && own.subagentRole != nil && own.developmentEnvFiles == true)
            #expect(ownSandbox.unixSockets != nil && ownSandbox.sshTargets != nil && (ownSandbox.keychainItems != nil) == secrets && (ownSandbox.proxyCredentials != nil) == secrets)

            let result = role.profile(for: project, catalog: catalog)
            #expect(result != AgentRole.unreadableProfile && result.filesystem == .project(extraRoots: []) && result.extraRoots.isEmpty && result.shell == .on)
            #expect(!result.network && !result.webSearch && result.allowedDomains == nil)
            #expect(result.browser == .off && result.connectors == .off && result.cookieImport == .none)
            #expect(result.mcpServers == nil && result.subagentRole == nil && result.developmentEnvFiles == nil && !result.audit)
            let sandbox = try #require(result.commandSandbox)
            #expect(sandbox.unixSockets == nil && sandbox.keychainItems == nil && sandbox.proxyCredentials == nil && sandbox.sshTargets == nil)
            var plain = project; plain.accessPresets = ["swift"]; plain.sandboxCommands = nil
            let toolchain = try #require(plain.commandSandbox(extraRoots: []))
            #expect(sandbox.read == toolchain.read && sandbox.write == toolchain.write)
            #expect(sandbox.unsandboxed == toolchain.unsandboxed + ["zsh scripts/test.sh"])

            #expect(result.commandInspection.deny == base.profile.commandInspection.deny + AgentRole.workerDeniedCommands && result.commandInspection.ask == base.profile.commandInspection.ask)
            for command in ["git push origin main", "gh pr create", "codesign -s - x"] {
                guard case .deny = AgentCommandPolicy.inspectRestriction(command: command, profile: result, cwd: project.path, boundary: true) else { Issue.record("Not denied: \(command)"); continue }
            }
            #expect(AgentCommandPolicy.inspectRestriction(command: "git commit -m x", profile: result, cwd: project.path, boundary: true) == .allow)
            for addOns in RoleAddOn.allCases.map({ Set([$0]) }) + [Set(RoleAddOn.allCases)] {
                #expect(role.profile(for: project, addOns: addOns, sharedRoots: shared, catalog: catalog) == result)
            }
        }
    }

    // The Editor keeps its own kind of shell and gets no sandbox with project grants.
    var edited = grantedProject(role: AgentRoleID.editor); edited.commandSandbox = nil
    let editor = role.profile(for: edited)
    #expect(editor.shell == preset(AgentRoleID.editor).profile.shell && editor.commandSandbox == nil && !editor.network && editor.browser == .off && editor.cookieImport == .none)

    var chat = Chat(id: "a", projectID: edited.id, title: "", model: ""); chat.roleID = id; chat.roleAddOns = RoleAddOn.allCases.map(\.rawValue)
    #expect(chat.permissions(in: edited, catalog: catalog, sharedRoots: shared) == editor)
}

/// A build before backlog runs reads the chat of a worker, and this build reads a chat of that one.
@Test func aBacklogWorkerChatIsClosedInAnOlderBuild() throws {
    struct OlderChat: Codable { var id: String; var roleID: String? }
    var project = Project(path: "/tmp/older"); project.chatRoleID = AgentRoleID.fullOperator
    var chat = Chat(id: "a", projectID: project.id, title: "", model: "")
    chat.roleID = AgentRoleID.autonomyBacklogWorker; chat.autonomyBacklogItemKey = "key"; chat.inheritsProjectAccess = true
    #expect(try JSONDecoder().decode(OlderChat.self, from: JSONEncoder().encode(chat)).roleID == "autonomy-backlog-worker")
    chat.roleID = AgentRoleID.autonomyBacklogWorkerOffline
    let offline = try JSONEncoder().encode(chat)
    #expect(try JSONDecoder().decode(Chat.self, from: offline) == chat && JSONDecoder().decode(OlderChat.self, from: offline).roleID == "autonomy-backlog-worker-offline")
    // Every build since the first internal role closes a role with this prefix that it does not know.
    chat.roleID = "autonomy-backlog-worker-of-a-newer-build"
    #expect(chat.permissions(in: project, catalog: catalog, sharedRoots: []) == AgentRole.unreadableProfile)

    var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(chat)) as? [String: Any])
    stored["autonomyBacklogItemKey"] = nil
    #expect(try JSONDecoder().decode(Chat.self, from: JSONSerialization.data(withJSONObject: stored)).autonomyBacklogItemKey == nil)
    project.autonomyHotspots = ["a"]; project.autonomyProtectedPaths = ["b"]; project.autonomyVerifyCommand = "make test"; project.autonomyVerifyPrepareCommand = "make deps"
    // A project of an older build has no offline setting, which means off.
    #expect(!project.usesOfflineBacklogWorker && project.allowOfflineBacklogWorker == nil)
    for (value, uses) in [(nil, false), (false, false), (true, true)] as [(Bool?, Bool)] {
        project.allowOfflineBacklogWorker = value
        let decoded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        #expect(decoded == project && decoded.usesOfflineBacklogWorker == uses)
    }
}

@Test func anAssistantAuditIsAStrictReaderAlsoInAnOlderBuild() throws {
    var chat = Chat(id: "a", projectID: UUID(), title: "", model: "")
    chat.autonomyRoleKind = .assistantAudit; chat.archived = true
    let data = try JSONEncoder().encode(chat)
    #expect(try JSONDecoder().decode(Chat.self, from: data) == chat)
    #expect(chat.isAssistantAudit && chat.isWakeupAudit && !chat.isTakeoverAudit && chat.hasNoEngineSession && chat.isStrictReader)
    chat.userJoined = true
    #expect(chat.isWakeupAudit && !chat.hasNoEngineSession)

    // An older build does not know the role, as this one does not know a later role.
    let json = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "assistantAudit", with: "fromTheFuture")
    let older = try JSONDecoder().decode(Chat.self, from: Data(json.utf8))
    #expect(older.autonomyRoleKind == .unknown && ChatAutonomyRoleKind.unknownFallback == .unknown && !older.isWakeupAudit)
    #expect(older.isStrictReader && older.isArchived && !older.takesMessages)
    for chat in [chat, older] { #expect(chat.resolvedRole(in: project(), catalog: catalog).id == AgentRoleID.reader) }
}

@Test func assistantSettingsAreOffByDefaultAndSurviveOtherBuilds() throws {
    func expectDefaults(_ state: SavedState) {
        #expect(state.resolvedAssistantMode == .off && !state.isAssistantShadowExtended && !state.isAssistantRampRaised && state.resolvedAssistantEnabledProjects.isEmpty)
        #expect(state.assistantShadowStartedAt == nil && state.assistantLiveEnabledAt == nil)
    }
    var state = SavedState()
    expectDefaults(state)
    let started = Date(timeIntervalSince1970: 1_800_000_000), project = UUID()
    state.assistantMode = .live; state.assistantShadowStartedAt = started; state.assistantShadowExtended = true
    state.assistantLiveEnabledAt = started.addingTimeInterval(60); state.assistantRampRaised = true; state.assistantEnabledProjects = [project]
    let data = try JSONEncoder().encode(state)
    let decoded = try JSONDecoder().decode(SavedState.self, from: data)
    #expect(decoded.resolvedAssistantMode == .live && decoded.isAssistantShadowExtended && decoded.isAssistantRampRaised)
    #expect(decoded.assistantShadowStartedAt == started && decoded.assistantLiveEnabledAt == started.addingTimeInterval(60))
    #expect(decoded.resolvedAssistantEnabledProjects == [project])

    var stored = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    stored["assistantMode"] = "fromTheFuture"
    #expect(try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: stored)).assistantMode == .off)
    let legacy = stored.filter { !$0.key.hasPrefix("assistant") }
    #expect(legacy.count == stored.count - 6)
    expectDefaults(try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: legacy)))
}

@Test func theNoSecretsSummaryNamesOnlyWhatIsTakenAway() {
    var project = grantedProject(role: AgentRoleID.developer)
    #expect(AgentRole.strippedExtraRoots(for: project).map(\.path) == ["/Users/me/data", "/Users/me/docs"])
    #expect(AgentRole.noSecretsStrippedSummary(for: project, language: .english)
        == "Not available in this run: Keychain items: 1, proxy credentials: 1, extra folders: 2, project MCP servers: 1, .env* files, the browser, Apple code signing, Docker (daemon socket), Vercel, Mail and connectors, My Chrome.")
    #expect(AgentRole.noSecretsStrippedSummary(for: project, language: .russian)?.hasPrefix("Недоступно в этом запуске: элементы Связки ключей: 1, прокси-ключи: 1, внешние папки: 2") == true)
    // The Editor never had the folders or the .env files.
    project.chatRoleID = AgentRoleID.editor
    let editor = AgentRole.noSecretsStrippedSummary(for: project, language: .english)
    #expect(editor?.contains("extra folders") == false && editor?.contains(".env") == false && editor?.contains("the browser") == true)
}

@Test func legacyStateMigratesToRolesOnceWithoutChangingBehaviour() throws {
    var state = SavedState()
    var full = Project(path: "/tmp/full"); full.accessMode = .fullAccess; full.defaultChatAccessMode = .fullAccess
    var standard = Project(path: "/tmp/standard"); standard.accessMode = .standard
    let bare = Project(path: "/tmp/bare")
    state.projects = [full, standard, bare]
    var inherited = Chat(id: "a", projectID: full.id, title: "", model: ""); inherited.inheritsProjectAccess = true
    var explicitFull = Chat(id: "b", projectID: full.id, title: "", model: ""); explicitFull.accessMode = .fullAccess
    var explicitStandard = Chat(id: "c", projectID: full.id, title: "", model: ""); explicitStandard.accessMode = .standard
    let legacy = Chat(id: "d", projectID: full.id, title: "", model: "")
    state.chats = [inherited, explicitFull, explicitStandard, legacy]
    let before = state.chats.map { $0.resolvedAccessMode(in: full) }
    let migrated = state.migrateRoles(now: Date(timeIntervalSince1970: 1)), again = state.migrateRoles()
    #expect(migrated && !again)
    #expect(state.chats.map(\.roleID) == [nil, AgentRoleID.fullOperator, AgentRoleID.editor, AgentRoleID.editor])
    #expect(state.chats.map { $0.resolvedAccessMode(in: state.projects[0]) } == before)
    #expect(state.projects[0].chatRoleID == AgentRoleID.fullOperator && state.projects[0].jobRoleID == AgentRoleID.routineOperator)
    #expect(state.projects[1].chatRoleID == nil && state.projects[1].jobRoleID == AgentRoleID.editor)
    #expect(state.projects[2].chatRoleID == nil && state.projects[2].jobRoleID == nil)
    #expect(state.roleMigration?.chats["inherited"] == 1 && state.roleMigration?.chats["fullAccess->operator"] == 1 && state.roleMigration?.chats["none->editor"] == 1)
    #expect(state.roleMigration?.jobs["fullAccess->routine-operator"] == 1)
    // Still decodable by a build without roles: the access fields are untouched.
    let restored = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state))
    #expect(restored.projects[0].accessMode == .fullAccess && restored.chats[1].accessMode == .fullAccess && restored.roleMigration != nil)
    #expect(state.chats[0].resolvedRole(in: state.projects[0], catalog: catalog).id == AgentRoleID.fullOperator)
    #expect(state.chats[0].inheritsProjectRole && !state.chats[1].inheritsProjectRole)
}

@Test func scheduledJobsNeverRunAboveTheProjectJobRole() {
    var project = project(); project.jobRoleID = AgentRoleID.editor
    var job = ManagedJob(); job.roleID = AgentRoleID.fullOperator
    #expect(job.role(project: project, catalog: catalog).id == AgentRoleID.editor)
    job.roleID = AgentRoleID.reader
    #expect(job.role(project: project, catalog: catalog).id == AgentRoleID.reader)
    job.roleID = nil
    #expect(job.role(project: project, catalog: catalog).id == AgentRoleID.editor)
    let descriptor = AgentDescriptor(context: .init(connection: .originalCodex, accountRevision: UUID()), identityMode: .appOwnedHome,
                                     capabilities: [.scheduledExecution], permissions: .codexProjectPolicy, routes: [.direct])
    let request = job.executionRequest(runID: UUID(), project: project, descriptor: descriptor)
    #expect(request.permissions == .profile(preset(AgentRoleID.editor).profile(for: project), root: project.path))
    var legacy = Project(path: "/tmp/legacy-full"); legacy.accessMode = .fullAccess
    #expect(job.executionRequest(runID: UUID(), project: legacy, descriptor: descriptor).permissions == .profile(.unrestricted, root: legacy.path))
}

// MARK: - Contract

@Test func permissionSupportReportsApproximationsInsteadOfDowngrading() {
    let developer = preset(AgentRoleID.developer).profile
    #expect(AgentPermissionSupport.codexProjectPolicy.approximations(developer) == [.commandInspection])
    #expect(AgentPermissionSupport.claudeRestrictedFiles.approximations(developer).isEmpty)
    #expect(AgentPermissionSupport.claudeRestrictedFiles.approximations(preset(AgentRoleID.editor).profile) == [.shell])
    #expect(AgentPermissionSupport.codexProjectPolicy.approximations(preset(AgentRoleID.reader).profile) == [.shell, .connectors, .scratch])
    var offline = developer; offline.network = false
    #expect(AgentPermissionSupport.claudeRestrictedFiles.approximations(offline) == [.network])
    // Codex now enforces My Chrome with app-issued, revocable extension capabilities.
    #expect(AgentPermissionSupport.codexProjectPolicy.enforced.contains(.userChrome))
    #expect(AgentPermissionSupport.codexProjectPolicy.approximations(.unrestricted).isEmpty)
    // Audit mode is judged by what actually runs.
    #expect(AgentPermissionSupport.codexProjectPolicy.approximations(preset(AgentRoleID.routineOperator).profile).isEmpty)
    var prompting = AgentPermissionProfile.unrestricted; prompting.approvals = .ask
    #expect(!AgentPermissionSupport.codexProjectPolicy.accepts(.profile(prompting, root: "/x")))
    #expect(!AgentPermissionSupport.externalPolicyOnly.accepts(.profile(developer, root: "/x")))
    #expect(AgentPermissionSupport.externalPolicyOnly.accepts(.externalPolicyDenyPrompts))
    #expect(AgentPermissionIntent.workspaceWrite(root: "/x", network: false, approval: .ask) == .profile(.workspace(), root: "/x"))
}

// MARK: - Codex encoding

@Test func codexEncodesEveryRolePreset() {
    let path = "/tmp/roles-project"
    let project = project(path, extraRoots: [.init(path: "/Users/me/fringe", writable: true), .init(path: "/Users/me/.codex", writable: false)])
    let reader = preset(AgentRoleID.reader).profile(for: project)
    #expect(reader.codexThreadParameters == ["approvalPolicy": .string("never"), "sandbox": .string("read-only")])
    #expect(reader.codexTurnParameters(projectPath: path)["sandboxPolicy"] == .object(["type": .string("readOnly")]))
    #expect(reader.codexConfiguration.isEmpty)
    let editor = preset(AgentRoleID.editor).profile(for: project)
    #expect(editor.codexThreadParameters == ["approvalPolicy": .string("on-request"), "sandbox": .string("workspace-write")])
    #expect(editor.codexTurnParameters(projectPath: path)["sandboxPolicy"] == .object(["type": .string("workspaceWrite"), "writableRoots": .array([.string(path)]), "networkAccess": .bool(false)]))
    #expect(editor.codexConfiguration == ["web_search": .string("disabled")])
    let developer = preset(AgentRoleID.developer).profile(for: project)
    #expect(developer.codexThreadParameters["approvalPolicy"] == .string("on-request"))
    #expect(developer.codexTurnParameters(projectPath: path)["sandboxPolicy"] == .object(["type": .string("workspaceWrite"), "writableRoots": .array([.string(path), .string("/Users/me/fringe")]), "networkAccess": .bool(true)]))
    let routine = preset(AgentRoleID.routineOperator).profile(for: project)
    #expect(routine.codexThreadParameters == ["approvalPolicy": .string("never"), "sandbox": .string("danger-full-access")]) // audit mode
    var enforced = routine; enforced.audit = false
    #expect(enforced.codexThreadParameters == ["approvalPolicy": .string("never"), "sandbox": .string("workspace-write")]) // blocked never waits
    let full = AgentPermissionProfile.unrestricted
    #expect(full.codexTurnParameters(projectPath: path) == ["approvalPolicy": .string("never"), "sandboxPolicy": .object(["type": .string("dangerFullAccess")])])
    // The browser table is switched off for a role without a browser, and left alone otherwise.
    let table: JSONValue = .object(["mcp_servers.switchboard_browser": .object(["command": .string("/usr/bin/python3"), "enabled": .bool(true), "required": .bool(true)])])
    var headless = developer; headless.browser = .off
    #expect(headless.codexThreadConfiguration(browser: table)["mcp_servers.switchboard_browser"]["enabled"].bool == false)
    #expect(developer.codexThreadConfiguration(browser: table)["mcp_servers.switchboard_browser"]["enabled"].bool == true)
    #expect(editor.codexThreadConfiguration(browser: table)["web_search"].string == "disabled")
}

// MARK: - Claude encoding

@Test func claudeEncodesEditorAndOperatorExactlyAsTheOldModes() throws {
    let editor = try claudeArguments(preset(AgentRoleID.editor), agents: #"{"w":{"description":"d","prompt":"p"}}"#)
    #expect(editor.contains("--strict-mcp-config") && editor.contains("--safe-mode") && editor.contains("--restricted"))
    #expect(value(after: "--tools", in: editor) == "Read,Glob,Grep,Write,Edit,Skill")
    #expect(value(after: "--permission-mode", in: editor) == "acceptEdits") // project writes no longer ask
    #expect(try settings(editor) == .object(["crossSessionInbound": .string("refuse"), "cleanupPeriodDays": .number(90)]))
    #expect(!editor.contains("--agents") && !editor.contains("--chrome") && !editor.contains("--add-dir"))
    let operatorArgs = try claudeArguments(preset(AgentRoleID.fullOperator), agents: #"{"w":{"description":"d","prompt":"p"}}"#)
    #expect(!operatorArgs.contains("--strict-mcp-config") && !operatorArgs.contains("--safe-mode") && !operatorArgs.contains("--restricted") && !operatorArgs.contains("--tools"))
    #expect(value(after: "--permission-mode", in: operatorArgs) == "bypassPermissions" && !operatorArgs.contains("--chrome"))
    #expect(try settings(operatorArgs)["permissions"]["ask"].array.count == ClaudeIntegration.connectorApprovalRules.count)
    #expect(value(after: "--agents", in: operatorArgs) == #"{"w":{"description":"d","prompt":"p"}}"#)
    let scheduled = try claudeArguments(preset(AgentRoleID.fullOperator), scheduled: true)
    #expect(try settings(scheduled)["permissions"] == .null && !scheduled.contains("--chrome"))
    #expect(try settings(scheduled)["crossSessionInbound"] == .string("refuse"))
    // Audit mode runs exactly like the operator; only the hook is registered to record.
    let audit = try claudeArguments(preset(AgentRoleID.routineOperator), scheduled: true)
    #expect(audit == (try ClaudeIntegration.arguments(id: value(after: "--session-id", in: audit)!, resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile, model: "", effort: nil, scheduled: true, userChrome: true)))
}

@Test func claudeEncodesReaderDeveloperAndRoutineRoles() throws {
    let project = project(extraRoots: [.init(path: "/Users/me/fringe", writable: true)])
    let reader = try claudeArguments(preset(AgentRoleID.reader), browser: true)
    #expect(value(after: "--tools", in: reader) == "Read,Glob,Grep,Write,Edit,WebFetch,WebSearch,Agent,SendMessage,Skill")
    #expect(value(after: "--permission-mode", in: reader) == "default" && reader.contains("--restricted") && !reader.contains("--strict-mcp-config"))
    let readerSettings = try settings(reader)["permissions"]
    #expect(readerSettings["allow"].array == [.string("Write(research/**)"), .string("Edit(research/**)"), .string("WebFetch"), .string("WebSearch"), .string("mcp__claude_ai_*")])
    #expect(readerSettings["deny"].array.contains(.string("Read(~/.ssh/**)")))
    #expect(readerSettings["deny"].array.contains { ($0.string ?? "").hasPrefix("mcp__claude_ai_*__*send") })
    #expect(reader.contains("--mcp-config") && reader.contains("mcp__switchboard_browser"))
    let developer = try claudeArguments(preset(AgentRoleID.developer), agents: #"{"w":{"description":"d","prompt":"p","tools":["Read","Bash","Write"]}}"#, project: project)
    #expect(value(after: "--tools", in: developer) == "Read,Glob,Grep,Write,Edit,Bash,WebFetch,WebSearch,Agent,SendMessage,Skill")
    #expect(value(after: "--permission-mode", in: developer) == "acceptEdits" && !developer.contains("--restricted"))
    #expect(value(after: "--add-dir", in: developer) == "/Users/me/fringe" && developer.contains("--strict-mcp-config"))
    let developerSettings = try settings(developer)["permissions"]
    // Commands run in the project's sandbox, so no blanket Bash rule would auto-approve one that leaves it.
    #expect(developerSettings["additionalDirectories"].array == [.string("/Users/me/fringe")] && !developerSettings["allow"].array.contains(.string("Bash")))
    #expect(try settings(developer)["sandbox"]["enabled"] == .bool(true))
    #expect(developerSettings["ask"] == .null)
    #expect(value(after: "--agents", in: developer) == #"{"w":{"description":"d","disallowedTools":[],"prompt":"p","tools":["Read","Bash","Write"]}}"#)
    var routine = preset(AgentRoleID.routineOperator).profile; routine.audit = false
    let closed = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: routine, model: "", effort: nil, scheduled: true)
    #expect(closed.contains("--strict-mcp-config"))
    let closedSettings = try settings(closed)["permissions"]
    #expect(!(closedSettings["allow"].array + closedSettings["deny"].array).contains { ($0.string ?? "").hasPrefix("mcp__claude_ai_") })
    routine = ManagedJob.applyingRemoteConnectors(true, to: routine)
    let enforced = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: routine, model: "", effort: nil, scheduled: true,
                                                   projectAgents: #"{"w":{"description":"d","prompt":"p","tools":["Read","Bash","Write"]}}"#, userChrome: true)
    #expect(!enforced.contains("--strict-mcp-config") && !enforced.contains("--chrome") && value(after: "--permission-mode", in: enforced) == "acceptEdits")
    let routineSettings = try settings(enforced)["permissions"]
    #expect(routineSettings["ask"] == .null && routineSettings["deny"].array.contains { ($0.string ?? "").hasPrefix("mcp__claude_ai_*__*send") })
    // The worker is capped to the reader role whatever its file says.
    #expect(value(after: "--agents", in: enforced) == #"{"w":{"description":"d","disallowedTools":["Bash","Edit","Write"],"prompt":"p","tools":["Read"]}}"#)
}

@Test func claudeInteractiveAndHeadlessRunsDoNotReceiveAskUserQuestion() throws {
    let support = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true)
    let cases: [(String, Bool)] = [
        (AgentRoleID.reader, false),
        (AgentRoleID.editor, false),
        (AgentRoleID.developer, false),
        (AgentRoleID.routineOperator, true),
        (AgentRoleID.editor, true),
        (AgentRoleID.developer, true),
    ]
    for (roleID, scheduled) in cases {
        let profile = support.running(preset(roleID).profile)
        let policy = ClaudeLaunchPolicy(profile, scheduled: scheduled, userChromeEnabled: false, boundary: true)
        #expect(policy.tools?.contains("AskUserQuestion") == false, "\(roleID) scheduled=\(scheduled)")
        #expect(!policy.permits(tool: "AskUserQuestion"), "\(roleID) scheduled=\(scheduled)")
        let args = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: profile,
                                                   model: "", effort: nil, scheduled: scheduled)
        let toolsArg = try #require(value(after: "--tools", in: args))
        #expect(!toolsArg.split(separator: ",").contains("AskUserQuestion"), "\(roleID) scheduled=\(scheduled)")
    }
}

@Test func claudeHookInspectsCommandsByRole() {
    let developer = ClaudeLaunchPolicy(preset(AgentRoleID.developer).profile, scheduled: false, userChromeEnabled: false)
    #expect(developer.inspectsCommands && developer.hooks["PreToolUse"].array.first?["matcher"].string == "Bash")
    // Delegating roles may continue their sub-agents; the sub-agents themselves get no SendMessage.
    #expect(developer.permits(tool: "SendMessage") && developer.hooks["PreToolUse"].array.last?["matcher"].string == "SendMessage")
    #expect(developer.subagentTools?.contains("SendMessage") == false && developer.subagentTools?.contains("Agent") == true)
    #expect(developer.inspect(command: "swift build") == .allow)
    #expect(developer.inspect(command: "rm -rf .build") == .ask) // no cwd known: ask
    #expect(developer.inspect(command: "rm -rf .build Tests/tmp", cwd: "/p/proj") == .allow)
    #expect(developer.inspect(command: "rm -rf /tmp/roles-x /private/var/folders/ab/T/y", cwd: "/p/proj") == .allow)
    #expect(developer.inspect(command: "rm -rf /p/proj/build && swift build", cwd: "/p/proj") == .allow)
    for risky in ["rm -rf ../other", "rm -rf ~/Library", "rm -rf $HOME/x", "rm -rf /p/other", "rm -rf /", "rm -rf .", "rm -fr /p/projx", "rm -r /Users/x"] {
        #expect(developer.inspect(command: risky, cwd: "/p/proj") == .ask, "\(risky)")
    }
    #expect(developer.inspect(command: "git push origin main", cwd: "/p/proj") == .allow)
    #expect(developer.inspect(command: "cd /tmp && sudo rm -rf /") == .deny(ClaudeIntegration.roleDenyRefusal("sudo")))
    // The deny list stays a denial; its text rules out a workaround and names the app's tool where one exists.
    #expect(ClaudeIntegration.roleDenyRefusal("sudo", language: .russian).hasPrefix("Команда запрещена ролью: sudo. Обход не допускается")
            && ClaudeIntegration.roleDenyRefusal("sudo", language: .english).hasPrefix("The role forbids this command: sudo. No workaround is allowed"))
    #expect(developer.inspect(command: "osascript -e 'tell app \"Safari\" to quit'") == .deny(ClaudeIntegration.roleDenyRefusal("osascript")))
    #expect(ClaudeIntegration.roleDenyRefusal("osascript", language: .english).contains("browser tools")
            && ClaudeIntegration.roleDenyRefusal("osascript", language: .russian).contains("инструменты браузера"))
    #expect(ClaudeIntegration.roleDenyRefusal("launchctl", language: .english).contains("`request_app_restart`")
            && ClaudeIntegration.roleDenyRefusal("launchctl", language: .russian).contains("`request_app_restart`"))
    #expect(!ClaudeIntegration.roleDenyRefusal("diskutil", language: .english).contains("request_app_restart"))
    // A direct `security` stays denied; the text names the project's Keychain items and the one request for another item.
    #expect(developer.inspect(command: "security find-generic-password -s api -w") == .deny(ClaudeIntegration.roleDenyRefusal("security")))
    #expect(ClaudeIntegration.roleDenyRefusal("security", language: .english).contains("Keychain items listed in the project settings")
            && ClaudeIntegration.roleDenyRefusal("security", language: .english).contains("`addKeychainItems`")
            && ClaudeIntegration.roleDenyRefusal("security", language: .russian).contains("`addKeychainItems`"))
    #expect(!ClaudeIntegration.roleDenyRefusal("sudo", language: .english).contains("addKeychainItems"))
    #expect(developer.inspect(command: "pseudo tool") == .allow && developer.inspect(command: "FOO=1 sudo ls") != .allow && developer.inspect(command: "echo hi; sudo ls") != .allow)
    #expect(developer.inspect(command: "git push --force origin main") != .allow)
    let unattended = ClaudeLaunchPolicy(preset(AgentRoleID.developer).profile, scheduled: true, userChromeEnabled: false)
    #expect(unattended.inspect(command: "rm -rf build") == .deny(ClaudeIntegration.unattendedRefusal()), "An unattended run must not wait")
    // Refusals that cannot ask name the route: one settings proposal when the inbox exists, the blocker in the final message.
    for outsideSandbox in [false, true] {
        let ru = ClaudeIntegration.unattendedRefusal(outsideSandbox: outsideSandbox, language: .russian)
        let en = ClaudeIntegration.unattendedRefusal(outsideSandbox: outsideSandbox, language: .english)
        #expect(ru.contains("Не ищи обход") && ru.contains("одно предложение настроек") && ru.contains("$SWITCHBOARD_SETTINGS_PROPOSALS") && ru.contains("блокер"))
        #expect(en.contains("Do not look for a workaround") && en.contains("one settings proposal") && en.contains("$SWITCHBOARD_SETTINGS_PROPOSALS") && en.contains("blocker"))
    }
    #expect(ClaudeIntegration.unattendedRefusal(outsideSandbox: true, language: .english).hasPrefix("A command outside the sandbox"))
    #expect(ClaudeIntegration.shellOffRefusal(language: .english).contains("only the user changes the chat's role")
            && ClaudeIntegration.shellOffRefusal(language: .russian).contains("роль чата меняет только он"))
    var offline = preset(AgentRoleID.developer).profile; offline.network = false
    let noNetwork = ClaudeLaunchPolicy(offline, scheduled: false, userChromeEnabled: false)
    if case .deny = noNetwork.inspect(command: "curl https://example.com") {} else { Issue.record("Network command must be denied") }
    #expect(noNetwork.inspect(command: "echo curl") == .allow)
    let editor = ClaudeLaunchPolicy(preset(AgentRoleID.editor).profile, scheduled: false, userChromeEnabled: false)
    #expect(!editor.inspectsCommands && editor.hooks == .null && !editor.permits(tool: "Bash") && editor.permits(tool: "Write"))
    #expect(!editor.permits(tool: "SendMessage"))
    let operatorPolicy = ClaudeLaunchPolicy(.unrestricted, scheduled: false, userChromeEnabled: true)
    #expect(operatorPolicy.permits(tool: "Bash") && operatorPolicy.permits(tool: "mcp__claude_ai_Gmail__send_message") && operatorPolicy.hooks == .null)
    let audit = ClaudeLaunchPolicy(preset(AgentRoleID.routineOperator).profile, scheduled: true, userChromeEnabled: false)
    #expect(audit.hooks != .null && audit.permissionMode == "bypassPermissions")
    #expect(ClaudeToolRule.matches("mcp__claude_ai_Gmail__send_message", "mcp__claude_ai_*__*send*"))
    #expect(!ClaudeToolRule.matches("mcp__claude_ai_Gmail__search_threads", "mcp__claude_ai_*__*send*"))
    #expect(ClaudeToolRule.matches("mcp__claude_ai_Gmail__label_message", "mcp__claude_ai_*__label*"))
}

private func fallbackPolicy(_ profile: AgentPermissionProfile) -> ClaudeLaunchPolicy {
    ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: false)
}

@Test func claudeHookLetsTheMediatedKeychainItemReadPassUnderTheBoundary() {
    var profile = preset(AgentRoleID.developer).profile
    profile.commandSandbox = .init(read: [], write: [], keychainItems: [.init(service: "isostudio-sentry", account: "auth-token"), .init(service: "deepgram")])
    let boundary = ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: false, boundary: true)
    let denied = ClaudeLaunchPolicy.CommandDecision.deny(ClaudeIntegration.roleDenyRefusal("security"))
    // The exact forms nono's argument allow-list admits, alone and in ordinary shell composition (the live 2026-11-21 commands).
    for command in ["security find-generic-password -s isostudio-sentry -a auth-token -w",
                    "security find-generic-password -w -a auth-token -s isostudio-sentry",
                    "security find-generic-password -s isostudio-sentry -a auth-token -w | wc -c",
                    "TOKEN=$(security find-generic-password -s isostudio-sentry -a auth-token -w 2>/dev/null); test -n \"$TOKEN\" && echo ok",
                    "KEY=\"$(security find-generic-password -s 'deepgram' -w)\" python3 scripts/transcribe.py",
                    "security find-generic-password -s deepgram -w"] {
        #expect(boundary.inspection(command: command, cwd: "/p/proj") == (.allow, nil), "\(command)")
    }
    // Everything else keeps the `security ` deny entry: another item or account, an item without an account read with one,
    // other subcommands or flags, a path, a redirection that is not harmless, and other deny entries.
    for command in ["security find-generic-password -s other -w",
                    "security find-generic-password -s isostudio-sentry -w",
                    "security find-generic-password -s isostudio-sentry -a other -w",
                    "security find-generic-password -s deepgram -a someone -w",
                    "security find-generic-password -s isostudio-sentry -a auth-token -g",
                    "security find-generic-password -s isostudio-sentry -a auth-token",
                    "security find-internet-password -s isostudio-sentry -a auth-token -w",
                    "security dump-keychain", "security find-certificate -c Apple", "security unlock-keychain",
                    "security find-generic-password -s deepgram -w > ~/secret.txt",
                    "security find-generic-password -s deepgram -w; security dump-keychain",
                    "echo $(security find-generic-password -s deepgram -w -k login.keychain)"] {
        #expect(boundary.inspection(command: command, cwd: "/p/proj").decision != .allow, "\(command)")
    }
    #expect(boundary.inspection(command: "security dump-keychain").decision == denied)
    // Only `security` by name is a read nono mediates; a path or a quoted name is never an item read, so the hook refuses them
    // (the deny entry matches the resolved command name; `/usr/bin/security` exits 127 under nono anyway).
    let items = profile.commandSandbox?.keychainItems ?? []
    #expect(KeychainItemRule.isItemRead("security find-generic-password -s deepgram -w 2>/dev/null", items: items))
    #expect(!KeychainItemRule.isItemRead("/usr/bin/security find-generic-password -s deepgram -w", items: items))
    #expect(!KeychainItemRule.isItemRead("'security' find-generic-password -s deepgram -w", items: items))
    #expect(!KeychainItemRule.isItemRead("security find-generic-password -s deepgram -w", items: []))
    #expect(boundary.inspect(command: "/usr/bin/security find-generic-password -s deepgram -w")
            == fallbackPolicy(profile).inspect(command: "/usr/bin/security find-generic-password -s deepgram -w"))
    #expect(boundary.inspect(command: "security find-generic-password -s deepgram -w && sudo ls") == .deny(ClaudeIntegration.roleDenyRefusal("sudo")))
    for written in ["/usr/bin/security find-generic-password -s deepgram -w", "'security' find-generic-password -s deepgram -w",
                    "\"security\" find-generic-password -s deepgram -w", "\\security find-generic-password -s deepgram -w",
                    "se'cu'rity find-generic-password -s deepgram -w", "/usr/bin/env security find-generic-password -s deepgram -w"] {
        #expect(boundary.inspection(command: written, cwd: "/p/proj") == (denied, "denyList"), "\(written)")
    }
    // Wrappers the hook already strips keep the exemption for the bare name.
    for wrapped in ["command security find-generic-password -s deepgram -w", "env security find-generic-password -s deepgram -w"] {
        #expect(boundary.inspection(command: wrapped, cwd: "/p/proj") == (.allow, nil), "\(wrapped)")
    }
    // Without the boundary (CLI sandbox fallback, nothing mediates `security`) or without listed items it stays denied.
    let fallback = ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: false)
    #expect(fallback.inspection(command: "security find-generic-password -s deepgram -w") == (denied, "denyList"))
    var empty = profile; empty.commandSandbox?.keychainItems = []
    let noItems = ClaudeLaunchPolicy(empty, scheduled: false, userChromeEnabled: false, boundary: true)
    #expect(noItems.inspection(command: "security find-generic-password -s deepgram -w") == (denied, "denyList"))
    // A reserved item never passes, even if it reached the list.
    var reserved = profile; reserved.commandSandbox?.keychainItems = [.init(service: "Claude Code-credentials")]
    let reservedPolicy = ClaudeLaunchPolicy(reserved, scheduled: false, userChromeEnabled: false, boundary: true)
    #expect(reservedPolicy.inspect(command: "security find-generic-password -s Claude\\ Code-credentials -w") == denied)
}

@Test func boundaryAllowsMediatedSigningIdentityLookupAndKeepsOtherSecurityFormsDenied() {
    var project = Project(path: "/p/proj")
    project.accessPresets = ["apple-signing"]
    let signingProfile = preset(AgentRoleID.developer).profile(for: project)
    let boundary = ClaudeLaunchPolicy(signingProfile, scheduled: false, userChromeEnabled: false, boundary: true)
    let denied = ClaudeLaunchPolicy.CommandDecision.deny(ClaudeIntegration.roleDenyRefusal("security"))

    // Under the external boundary with apple-signing, nono mediates `security find-identity …`; the hook admits bare unquoted calls.
    for allowed in ["security find-identity -v -p codesigning",
                    "security find-identity -v",
                    "which xcodegen tuist swift; security find-identity -v -p codesigning 2>&1 | head -n 10",
                    "security find-identity -v -p codesigning > /tmp/identities.txt 2>/dev/null",
                    "env security find-identity -v -p codesigning"] {
        #expect(boundary.inspection(command: allowed, cwd: "/p/proj") == (.allow, nil), "\(allowed)")
    }
    // Other security forms, absolute paths, quoted names, unsafe redirections and compound denials remain blocked.
    for blocked in ["/usr/bin/security find-identity -v -p codesigning",
                    "'security' find-identity -v -p codesigning",
                    "\"security\" find-identity -v -p codesigning",
                    "\\security find-identity -v -p codesigning",
                    "security cms -D -i profile.mobileprovision",
                    "security dump-keychain",
                    "security find-generic-password -s deepgram -w",
                    "security find-identity -v > ~/Desktop/out.txt",
                    "security find-identity -v && security dump-keychain"] {
        #expect(boundary.inspection(command: blocked, cwd: "/p/proj") == (denied, "denyList"), "\(blocked)")
    }
    // Under the external boundary, nono closes Keychain when apple-signing is off (and mediates only `find-identity`
    // when apple-signing is on), so bare unquoted `security find-identity …` reaches nono instead of stopping on denyList.
    let noSigningProfile = preset(AgentRoleID.developer).profile(for: Project(path: "/p/proj"))
    let noSigning = ClaudeLaunchPolicy(noSigningProfile, scheduled: false, userChromeEnabled: false, boundary: true)
    #expect(noSigning.inspection(command: "security find-identity -v -p codesigning 2>&1", cwd: "/p/proj") == (.allow, nil))
    #expect(noSigning.inspection(command: "security dump-keychain", cwd: "/p/proj") == (denied, "denyList"))
    // Without the boundary (CLI sandbox fallback), `security find-identity` stays denied with a hint naming `apple-signing`.
    let fallback = ClaudeLaunchPolicy(signingProfile, scheduled: false, userChromeEnabled: false, boundary: false)
    #expect(fallback.inspection(command: "security find-identity -v -p codesigning", cwd: "/p/proj") == (denied, "denyList"))
    #expect(ClaudeIntegration.roleDenyRefusal("security", language: .russian).contains("apple-signing"))
    #expect(ClaudeIntegration.roleDenyRefusal("security", language: .english).contains("apple-signing"))
}

@Test func commandHookMatchesTheResolvedCommandNameForEveryRestrictionList() {
    let developer = ClaudeLaunchPolicy(preset(AgentRoleID.developer).profile, scheduled: false, userChromeEnabled: false)
    func denied(_ entry: String) -> ClaudeLaunchPolicy.CommandDecision { .deny(ClaudeIntegration.roleDenyRefusal(entry)) }
    // A path, quotes, a backslash or wrappers with options in front of a denied command name the same command.
    let cases: [(String, String)] = [
        ("/usr/bin/security dump-keychain", "security"), ("'security' dump-keychain", "security"),
        ("\"security\" find-generic-password -s x -w", "security"), ("\\security dump-keychain", "security"),
        ("command security dump-keychain", "security"), ("command -p security dump-keychain", "security"),
        ("env security dump-keychain", "security"), ("env -i security dump-keychain", "security"),
        ("/usr/bin/env -u HOME A=1 security dump-keychain", "security"), ("env -S 'security dump-keychain'", "security"),
        ("exec -a name /usr/bin/security dump-keychain", "security"), ("nice -n 5 /usr/bin/sudo ls", "sudo"),
        ("nohup /usr/bin/osascript -e beep &", "osascript"), ("x=$('/usr/bin/osascript' -e beep)", "osascript"),
        ("./sudo ls", "sudo"), ("/bin/launchctl list", "launchctl"), ("/usr/sbin/diskutil list", "diskutil"),
        ("/usr/bin/defaults write com.apple.dock x -bool true", "defaults write"), ("'defaults' write x y", "defaults write"),
        ("/opt/homebrew/bin/git push --force origin main", "git push --force"), ("git push \"--force\" origin main", "git push --force"),
        ("'git' push -f origin main", "git push -f")
    ]
    for (command, entry) in cases {
        #expect(developer.inspection(command: command, cwd: "/p/proj") == (denied(entry), "denyList"), "\(command)")
    }
    // The resolved name is only matched as the command word: arguments, other names and lookups stay allowed.
    for command in ["echo /usr/bin/security", "ls /usr/sbin/diskutil", "/usr/local/bin/sudo-helper x", "which security",
                    "command -v security", "command -V osascript", "grep 'security ' notes.md", "defaults read com.apple.dock",
                    "/usr/bin/git push origin main"] {
        #expect(developer.inspection(command: command, cwd: "/p/proj") == (.allow, nil), "\(command)")
    }
    #expect(developer.inspect(command: "git push --force-with-lease origin main") == denied("git push --force"))
    // Multi-word entries keep matching as before, including a custom deny prefix for an argument path.
    #expect(developer.inspection(command: "defaults write x y z", cwd: "/p/proj") == (denied("defaults write"), "denyList"))
    var customProfile = preset(AgentRoleID.developer).profile
    customProfile.commandInspection.deny.append("rm -rf /")
    let custom = ClaudeLaunchPolicy(customProfile, scheduled: false, userChromeEnabled: false)
    #expect(custom.inspection(command: "/bin/rm -rf /", cwd: "/p/proj") == (denied("rm -rf /"), "denyList"))
    // The ask and network lists use the same resolution.
    #expect(developer.inspect(command: "/bin/rm -rf ~/Library", cwd: "/p/proj") == .ask)
    #expect(developer.inspect(command: "/bin/rm -rf build", cwd: "/p/proj") == .ask)
    #expect(developer.inspect(command: "rm -rf build", cwd: "/p/proj") == .allow)
    var offline = preset(AgentRoleID.developer).profile; offline.network = false
    let noNetwork = ClaudeLaunchPolicy(offline, scheduled: false, userChromeEnabled: false)
    #expect(noNetwork.inspection(command: "/usr/bin/curl https://example.com", cwd: "/p/proj").reason == "network")
    #expect(noNetwork.inspection(command: "'curl' https://example.com", cwd: "/p/proj").reason == "network")
    // Resolution itself: an unclosed quote is left as written; a trusted-command match never uses it.
    #expect(AgentCommandPolicy.resolvedHead("'security dump") == "'security dump")
    #expect(AgentCommandPolicy.resolvedHead("/usr/bin/env -i PATH=/x /usr/bin/security -v") == "security -v")
    #expect(AgentCommandPolicy.resolvedHead("xargs -I {} /bin/rm -rf {}") == "rm -rf {}")
}

@Test func claudeBoundarySettingsCarveOutOnlyTheProjectEnvTemplates() {
    // With development files open the rules leave env files to `closesEnvFile` and Seatbelt; only under the boundary.
    let open = preset(AgentRoleID.developer).profile
    #expect(ClaudeLaunchPolicy(open, scheduled: false, userChromeEnabled: false, boundary: true).denyRules.allSatisfy { !$0.contains("/.env") })
    #expect(fallbackPolicy(open).denyRules.contains("Read(**/.env)") && fallbackPolicy(open).denyRules.contains("Read(**/.env.*)"))
    var profile = open; profile.developmentEnvFiles = nil
    let boundary = ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: false, boundary: true)
    let fallback = fallbackPolicy(profile)
    let rules = ["Read(**/.env)", "Read(**/.env.*)"]
    let exceptions = ["Read(!**/.env.example)", "Read(!**/.env.sample)", "Read(!**/.env.template)"]
    #expect(boundary.denyRules.filter { $0.contains("/.env") } == rules + exceptions)
    #expect(fallback.denyRules.filter { $0.contains("/.env") } == rules)
    #expect(exceptions.allSatisfy { !boundary.allowRules.contains($0) })
}

// MARK: - Ledger

@Test func commandHookReadsQuotesHeredocsAndSubstitutionsLikeTheShell() {
    let developer = ClaudeLaunchPolicy(preset(AgentRoleID.developer).profile, scheduled: false, userChromeEnabled: false)
    func allowed(_ command: String) -> Bool { developer.inspect(command: command, cwd: "/p/proj") == .allow }
    // Data, not commands: quoted heredocs, single quotes, plain words in double quotes, commit messages.
    #expect(allowed("python3 -I - <<'EOF'\nprint('the role forbids `security` and sudo here')\nEOF\necho done"))
    #expect(allowed("cat > notes.md <<\"END\"\nRun `sudo ls` later.\nEND"))
    #expect(allowed("echo 'sudo ls; $(sudo ls) `security x`'"))
    #expect(allowed("git commit -m \"Explain why sudo and osascript are denied\""))
    #expect(allowed("grep -n \"sudo \" Sources/x.swift | head"))
    #expect(allowed("cat <<-EOF\n\tplain text with sudo\n\tEOF"))
    // Commands, even when nested or wrapped.
    for risky in ["echo \"$(sudo ls)\"", "echo \"`security find-generic-password`\"", "x=$(sudo ls)", "echo `sudo ls`",
                  "bash -c \"sudo ls\"", "sh -c 'osascript -e beep'", "nohup sudo ls &", "env A=1 sudo ls", "time sudo ls",
                  "cat <<EOF\n$(sudo ls)\nEOF", "(cd /tmp && sudo ls)", "ls | xargs sudo rm", "echo ok\nsudo ls"] {
        #expect(!allowed(risky), "\(risky)")
    }
    // An unclosed quote never hides what came before it.
    #expect(!allowed("sudo ls; echo \"unterminated"))
    #expect(ShellSegments.commands("a | b && c; d\ne").count == 5)
}

@Test func capabilityLedgerStoresRowsAggregatesAndSweeps() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite"), flushDelay: .milliseconds(10))
    let project = UUID()
    let old = Date().addingTimeInterval(-40 * 86_400)
    for index in 0..<250 {
        await ledger.record(.init(date: index == 0 ? old : Date(), chatID: "chat", runID: nil, projectID: project, roleID: AgentRoleID.developer, agent: "claude",
                                  record: .init(tool: "Bash", capability: .shell, target: "swift build \(index)", decision: index % 2 == 0 ? .used : .hookDenied), audit: false))
    }
    await ledger.flush()
    #expect(try await ledger.count() == 250)
    let recent = try await ledger.recent(days: 7)
    #expect(recent.count == 249 && recent.first?.target == "swift build 249" && recent.allSatisfy { $0.projectID == project })
    let daily = try await ledger.daily(days: 7)
    #expect(daily.map(\.count).reduce(0, +) == 249 && Set(daily.map(\.decision)) == [.used, .hookDenied])
    try await ledger.sweep()
    #expect(try await ledger.count() == 249)
    #expect(await ledger.lastError == nil)
}

@Test func capabilityLedgerBatchesOnOneWALConnectionReadableByAnotherOne() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("ledger.sqlite")
    let ledger = CapabilityLedger(file: file, flushDelay: .milliseconds(300))
    func decision(_ index: Int) -> CapabilityDecision {
        .init(chatID: "chat", runID: nil, projectID: nil, roleID: AgentRoleID.developer, agent: "claude",
              record: .init(tool: "Bash", capability: .shell, target: "step \(index)", decision: .used), audit: false)
    }
    // Rows recorded within the delay share one commit.
    for index in 0..<20 { await ledger.record(decision(index)) }
    #expect(await ledger.commitCount == 0)
    let deadline = Date().addingTimeInterval(15)
    while await ledger.commitCount < 1, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(await ledger.commitCount == 1)
    // Another connection (an older build opens the file per write) reads the rows while the ledger keeps its own open.
    func raw(_ sql: String) throws -> String? {
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let db = handle else { throw ClientFailure("open") }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }
    #expect(try raw("PRAGMA journal_mode") == "wal")
    #expect(try raw("SELECT COUNT(*) FROM decisions") == "20")
    // Quit writes the buffer at once; a second ledger on the same file sees every row.
    await ledger.record(decision(20))
    await ledger.flush()
    #expect(await ledger.commitCount == 2)
    #expect(try await CapabilityLedger(file: file).count() == 21)
    #expect(await ledger.lastError == nil)
}

// MARK: - Browser rights

@Test func browserRightsFollowTheRoleAndUnattendedRunsNeverImportAnySite() {
    func policy(_ id: String, scheduled: Bool = false) -> BrowserLaunchPolicy { BrowserLaunchPolicy(preset(id).profile, scheduled: scheduled) }
    #expect(policy(AgentRoleID.reader) == .init(allowEval: false, allowUpload: false, importScope: .any))
    #expect(policy(AgentRoleID.editor) == .init(allowEval: false, allowUpload: false, importScope: .any))
    #expect(policy(AgentRoleID.developer) == .init(allowEval: true, allowUpload: true, importScope: .any))
    #expect(policy(AgentRoleID.fullOperator) == .init(allowEval: true, allowUpload: true, importScope: .any))
    // Routines keep eval (the ledger shows they rely on it) but import only their own sites.
    #expect(policy(AgentRoleID.routineOperator, scheduled: true) == .init(allowEval: true, allowUpload: true, importScope: .listed))
    #expect(policy(AgentRoleID.fullOperator, scheduled: true).importScope == .listed)
    var none = preset(AgentRoleID.developer).profile; none.cookieImport = .none
    #expect(BrowserLaunchPolicy(none, scheduled: false).importScope == .none)
    let args = BrowserEnvironmentStore.serverArguments(resources: URL(fileURLWithPath: "/r"), root: URL(fileURLWithPath: "/b"), environment: UUID(),
                                                       grant: nil, policy: policy(AgentRoleID.editor))
    #expect(!args.contains("--allow-eval") && !args.contains("--allow-upload") && Array(args.suffix(2)) == ["--import-scope", "any"])
    let developer = BrowserEnvironmentStore.serverArguments(resources: URL(fileURLWithPath: "/r"), root: URL(fileURLWithPath: "/b"), environment: UUID(),
                                                            grant: nil, policy: policy(AgentRoleID.developer))
    #expect(developer.contains("--allow-eval") && developer.contains("--allow-upload"))
}

// MARK: - Claude advisor

@Test func claudeAdvisorAttachesOnlyToAWeakerMainModel() throws {
    #expect(ClaudeAdvisor.attached("opus", mainModel: "claude-sonnet-5-5") == "opus")
    #expect(ClaudeAdvisor.attached("opus", mainModel: "claude-haiku-4-5-20251001") == "opus")
    #expect(ClaudeAdvisor.attached("opus", mainModel: "claude-opus-5-5") == nil)
    #expect(ClaudeAdvisor.attached("fable", mainModel: "claude-opus-5-5") == "fable")
    #expect(ClaudeAdvisor.attached("fable", mainModel: "claude-fable-5-1") == nil)
    // The CLI default and unknown models stay without an advisor; so does no setting.
    #expect(ClaudeAdvisor.attached("opus", mainModel: "") == nil)
    #expect(ClaudeAdvisor.attached("opus", mainModel: "gpt-5.5") == nil)
    #expect(ClaudeAdvisor.attached(nil, mainModel: "claude-sonnet-5-5") == nil && ClaudeAdvisor.attached("", mainModel: "sonnet") == nil)

    let advised = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: preset(AgentRoleID.editor).profile(for: project()),
                                                  model: "claude-sonnet-5-5", effort: nil, advisor: "opus")
    #expect(try settings(advised)["advisorModel"] == .string("opus") && !advised.contains("--advisor"))
    let plain = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: preset(AgentRoleID.editor).profile(for: project()),
                                                model: "claude-sonnet-5-5", effort: nil)
    #expect(try settings(plain)["advisorModel"] == .null)
    // Requests saved before the advisor existed still decode.
    let selection = AgentModelSelection(context: AgentContext(connection: .appClaude, accountRevision: UUID()), model: "m", effort: "high")
    var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(selection)) as! [String: Any]
    object.removeValue(forKey: "advisor")
    let decoded = try JSONDecoder().decode(AgentModelSelection.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(decoded.advisor == nil && decoded.model == "m")
}

// MARK: - Folders for every project

@Test func sharedRootsReachOnlyRolesThatAcceptExtraFolders() {
    let shared: [AgentPermissionProfile.Root] = [.init(path: "/Users/me/Public/self-projects/", writable: true)]
    let own = project(extraRoots: [.init(path: "/Users/me/wiki", writable: false)])
    let developer = preset(AgentRoleID.developer).profile(for: own, sharedRoots: shared)
    #expect(developer.extraRoots == [.init(path: "/Users/me/wiki", writable: false), .init(path: "/Users/me/Public/self-projects", writable: true)])
    #expect(developer.commandSandbox?.write.contains("/Users/me/Public/self-projects") == true)
    #expect(preset(AgentRoleID.routineOperator).profile(for: own, sharedRoots: shared).extraRoots.contains { $0.path == "/Users/me/Public/self-projects" })
    for id in [AgentRoleID.editor, AgentRoleID.reader] {
        let profile = preset(id).profile(for: own, sharedRoots: shared)
        #expect(profile.extraRoots.isEmpty && profile.commandSandbox == nil)
    }
    // A folder the project already has keeps write access if either side grants it; the project itself is never added.
    let both = preset(AgentRoleID.developer).profile(for: own, sharedRoots: [.init(path: "/Users/me/wiki", writable: true), .init(path: own.path, writable: true)])
    #expect(both.extraRoots == [.init(path: "/Users/me/wiki", writable: true)])
    // Nothing is granted until the user adds a folder.
    #expect(preset(AgentRoleID.developer).profile(for: project()).extraRoots.isEmpty)
}

@Test func theAppsOwnKeychainItemsAreNeverGranted() {
    for service in ["ContextDesk.MobileRemote.v1", "Switchboard.WebPush.v1", "Switchboard.BrowserImportPolicy.v1",
                    "Switchboard.DirectRemote.v1", "Switchboard.Bridge.v1"] {
        #expect(KeychainItemRule.checked(.init(service: service)) == .failure(.reserved), "\(service)")
        #expect(KeychainItemRule.checked(.init(service: service.lowercased(), account: "me")) == .failure(.reserved), "\(service)")
    }
    // The stores read the names the rule reserves.
    #expect(RemoteVault.defaultService == AppIdentity.mobileRemoteKeychainService)
    #expect(KeychainItemRule.checked(.init(service: MailKeychain.service)) == .failure(.reserved))
}

@Test func sharedRootsRefuseTheHomeAndTheDataFolder() {
    let home = "/Users/me", data = ["/Users/me/Library/Application Support/Switchboard", "/Users/me/Library/Application Support/Context Desk"]
    func refusal(_ path: String) -> SharedRoots.Refusal? { SharedRoots.refusal(path, home: home, dataRoots: data) }
    #expect(refusal("~") == .home && refusal("/Users/me/") == .home)
    #expect(refusal("~/Library/Application Support/Switchboard") == .dataFolder)
    #expect(refusal("/Users/me/Library/Application Support/Context Desk/chats") == .dataFolder)
    #expect(refusal("/Users/me/Library") == .dataFolder && refusal("/") == .dataFolder)
    #expect(refusal("relative/folder") == .notAbsolute)
    #expect(refusal("~/Public/self-projects") == nil && SharedRoots.canonical("~/Public/self-projects/", home: home) == "/Users/me/Public/self-projects")
    let kept = SharedRoots.usable([.init(path: "~", writable: true), .init(path: data[0], writable: true), .init(path: "~/Public/x/../self-projects", writable: false),
                                   .init(path: "/Users/me/Public/self-projects", writable: true)], home: home, dataRoots: data)
    #expect(kept == [.init(path: "/Users/me/Public/self-projects", writable: true)])
    // The app's real data folder is refused without any arguments, so a stored entry can never reach a profile.
    #expect(SharedRoots.refusal(Locations.root.path) == .dataFolder && SharedRoots.refusal(NSHomeDirectory()) == .home)
    #expect(preset(AgentRoleID.developer).profile(for: project(), sharedRoots: [.init(path: NSHomeDirectory(), writable: true)]).extraRoots.isEmpty)
    #expect(SharedRoots.Refusal.home.message("~", language: .english).contains("home folder"))
}

@Test func sharedRootsRoundTripAndOldStatesDecodeWithoutThem() throws {
    var state = SavedState()
    state.sharedRoots = [.init(path: "/Users/me/Public/self-projects", writable: true)]
    let decoded = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(state))
    #expect(decoded.sharedRoots == state.sharedRoots)
    var old = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(SavedState())) as? [String: Any])
    old.removeValue(forKey: "sharedRoots")
    let legacy = try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(legacy.sharedRoots == nil)
}

@Test func scheduledJobsGetSharedRootsAsSet() throws {
    var job = ManagedJob(); job.roleID = AgentRoleID.routineOperator
    var own = project(); own.jobRoleID = AgentRoleID.routineOperator
    let descriptor = AgentDescriptor(context: .init(connection: .originalCodex, accountRevision: UUID()), identityMode: .appOwnedHome,
                                     capabilities: [.scheduledExecution], permissions: .codexProjectPolicy, routes: [.direct])
    let shared: [AgentPermissionProfile.Root] = [.init(path: "/Users/me/Public/self-projects", writable: true)]
    let request = job.executionRequest(runID: UUID(), project: own, descriptor: descriptor, sharedRoots: shared)
    #expect(request.permissions == .profile(preset(AgentRoleID.routineOperator).profile(for: own, sharedRoots: shared), root: own.path))
    guard case .profile(let profile, _) = request.permissions else { Issue.record("expected a role profile"); return }
    #expect(profile.extraRoots == shared)
}

@Test func scheduledConnectorsNeedTheJobsOptInAndARoleWithNetwork() throws {
    var own = project(); own.jobRoleID = AgentRoleID.routineOperator
    var job = ManagedJob()
    let closed = job.executionProfile(project: own, catalog: catalog, sharedRoots: [])
    #expect(closed.connectors == .off && closed == preset(AgentRoleID.routineOperator).profile(for: own))
    job.allowRemoteConnectors = true
    var expected = closed; expected.connectors = .read
    #expect(job.executionProfile(project: own, catalog: catalog, sharedRoots: []) == expected)
    let descriptor = AgentDescriptor(context: .init(connection: .originalCodex, accountRevision: UUID()), identityMode: .appOwnedHome,
                                     capabilities: [.scheduledExecution], permissions: .codexProjectPolicy, routes: [.direct])
    #expect(job.executionRequest(runID: UUID(), project: own, descriptor: descriptor).permissions == .profile(expected, root: own.path))
    // The editor has no network, so the opt-in opens nothing; wider connectors are never narrowed.
    job.roleID = AgentRoleID.editor
    #expect(job.executionProfile(project: own, catalog: catalog, sharedRoots: []).connectors == .off)
    #expect(ManagedJob.applyingRemoteConnectors(true, to: .unrestricted) == .unrestricted)
}

@Test func jobConnectorOptInPersistsAndOldJobsDecodeWithoutIt() throws {
    var job = ManagedJob(); job.allowRemoteConnectors = true
    #expect(try JSONDecoder().decode(ManagedJob.self, from: JSONEncoder().encode(job)).allowsRemoteConnectors)
    var old = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as? [String: Any])
    old.removeValue(forKey: "allowRemoteConnectors")
    let legacy = try JSONDecoder().decode(ManagedJob.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(legacy.allowRemoteConnectors == nil && !legacy.allowsRemoteConnectors)
}

@Test func claudeFileToolsReadOnlyTheProjectsDevelopmentEnvFilesUnderTheBoundary() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let project = root.appendingPathComponent("project"), shared = root.appendingPathComponent("shared"), nested = project.appendingPathComponent("vendor")
    for folder in [project.appendingPathComponent("apps/web"), project.appendingPathComponent("node_modules/pkg"), shared, nested] {
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    defer { try? manager.removeItem(at: root) }
    try Data().write(to: project.appendingPathComponent(".env.production"))
    try manager.createSymbolicLink(at: project.appendingPathComponent(".env.test"), withDestinationURL: project.appendingPathComponent(".env.production"))
    var settings = Project(path: project.path)
    settings.extraRoots = [.init(path: shared.path, writable: true), .init(path: nested.path, writable: true)]
    let profile = preset(AgentRoleID.developer).profile(for: settings)
    let policy = ClaudeLaunchPolicy(profile, scheduled: false, userChromeEnabled: false, boundary: true)
    func closed(_ path: String, writing: Bool = false, _ policy: ClaudeLaunchPolicy) -> Bool { policy.closesEnvFile(path, writing: writing, cwd: project.path) }
    for name in [".env", ".env.local", ".env.development.local", "apps/web/.env.local"] {
        #expect(!closed(project.path + "/" + name, policy) && closed(project.path + "/" + name, writing: true, policy), "\(name)")
    }
    #expect(!closed(".env.local", policy))
    for path in [project.path + "/.env.production", project.path + "/.env.staging", project.path + "/.ENV", project.path + "/.env.test", project.path + "/node_modules/pkg/.env",
                 shared.path + "/.env", shared.path + "/.env.local", nested.path + "/.env"] {
        #expect(closed(path, policy) && closed(path, writing: true, policy), "\(path)")
    }
    for name in [".env.example", ".envrc", "main.swift"] { #expect(!closed(project.path + "/" + name, writing: true, policy), "\(name)") }
    settings.developmentEnvFiles = false
    let off = ClaudeLaunchPolicy(preset(AgentRoleID.developer).profile(for: settings), scheduled: false, userChromeEnabled: false, boundary: true)
    #expect(closed(project.path + "/.env.local", off))
    // The project inside a granted parent folder is still the project.
    settings.developmentEnvFiles = nil; settings.extraRoots = [.init(path: root.path, writable: true)]
    let parent = ClaudeLaunchPolicy(preset(AgentRoleID.developer).profile(for: settings), scheduled: false, userChromeEnabled: false, boundary: true)
    #expect(!closed(project.path + "/.env.local", parent) && closed(shared.path + "/.env.local", parent))
    for writing in [true, false] {
        #expect(ClaudeIntegration.envFileRefusal("/p/.env", writing: writing, language: .russian) != ClaudeIntegration.envFileRefusal("/p/.env", writing: writing, language: .english))
    }
}

@Test func theCoordinatorIsAStrictReaderWhateverTheProjectGrants() {
    var project = Project(path: "/work/wiki")
    project.accessPresets = ["github"]; project.chatRoleID = AgentRoleID.developer
    project.extraRoots = [.init(path: "/work/other", writable: true)]
    project.keychainItems = [.init(service: "deepgram-api")]
    project.proxyCredentials = [.init(name: "api", upstream: "https://api.example.com", keychainService: "example-api", envVar: "EXAMPLE_KEY")]
    project.chatRoleAddOns = RoleAddOn.allCases.map(\.rawValue)
    let shared = [AgentPermissionProfile.Root(path: "/work/shared", writable: true)]
    var chat = Chat(session: .init(connection: .init(agent: .init(rawValue: "test"), id: UUID()), nativeID: "c"), projectID: project.id, title: "C", model: "")
    chat.inheritsProjectAccess = true
    let ordinary = chat.permissions(in: project, catalog: .init(), sharedRoots: shared)
    chat.coordinator = true
    let own = chat.permissions(in: project, catalog: .init(), sharedRoots: shared)
    #expect(ordinary.extraRoots.count == 2 && ordinary.commandSandbox?.keychainItems?.count == 1 && ordinary.browser == .appAndUserChrome && ordinary.connectors == .askWrites)
    #expect(own.filesystem == .readOnly && own.scratch == nil && own.shell == .off && own.approvals == .never)
    #expect(own.network && own.webSearch && own.browser == .app && own.connectors == .off)
    #expect(own.extraRoots.isEmpty && own.commandSandbox == nil && own.developmentEnvFiles == nil && chat.resolvedAddOns(in: project).isEmpty)
    // Neither the project's role nor a stored one changes it.
    for role in [nil] + AgentRoleID.order.map(Optional.some) {
        project.chatRoleID = role; chat.roleID = role
        #expect(chat.resolvedRole(in: project, catalog: .init()).id == AgentRoleID.reader && !chat.inheritsProjectRole)
        #expect(chat.permissions(in: project, catalog: .init(), sharedRoots: shared) == own)
    }
    // An ordinary Reader keeps its research folder and connector reads.
    let reader = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project, addOns: [])
    #expect(reader.scratch == "research" && reader.connectors == .read)
}

// MARK: - SSH add-on

private let sshTarget = AgentPermissionProfile.SSHTarget(host: "a.example.com", user: "deploy", keyName: "key_a")
private func sshProject() -> Project { var own = project(); own.sshTargets = [sshTarget]; return own }

@Test func onlyTheSSHAddOnOfAnEligibleRoleGetsTargets() {
    let own = sshProject()
    #expect(preset(AgentRoleID.developer).profile(for: own, addOns: [.ssh]).commandSandbox?.sshTargets == [sshTarget])
    var rest = preset(AgentRoleID.developer).profile(for: own, addOns: [.ssh]); rest.commandSandbox?.sshTargets = nil
    #expect(rest == preset(AgentRoleID.developer).profile(for: own))
    let every = Set(RoleAddOn.allCases)
    for role in AgentRoleCatalog.presets + AgentRoleCatalog.internalRoles + [catalog.role("autonomy-future")!] {
        #expect(role.profile(for: own).commandSandbox?.sshTargets == nil, "\(role.id)")
        #expect(role.profile(for: own, addOns: every, coordinator: true).commandSandbox?.sshTargets == nil, "\(role.id)")
        if ![AgentRoleID.developer, AgentRoleID.routineOperator].contains(role.id) {
            #expect(role.profile(for: own, addOns: every).commandSandbox?.sshTargets == nil, "\(role.id)")
        }
    }
    // A stored profile cannot bring its own targets, also when the role never compiles a sandbox from the project.
    var stored = AgentRole(id: "mine", titleRU: "", titleEN: "", summaryRU: "", summaryEN: "", profile: preset(AgentRoleID.developer).profile, builtin: false)
    stored.profile.filesystem = .readOnly
    stored.profile.commandSandbox = .init(read: [], write: [], sshTargets: [sshTarget])
    #expect(stored.profile(for: own).commandSandbox != nil && stored.profile(for: own).commandSandbox?.sshTargets == nil)
    var offline = AgentRole(id: "offline", titleRU: "", titleEN: "", summaryRU: "", summaryEN: "", profile: preset(AgentRoleID.developer).profile, builtin: false)
    offline.profile.network = false
    #expect(offline.profile(for: own, addOns: [.ssh]).commandSandbox?.sshTargets == nil)
    // Scheduled runs use the role alone.
    var job = ManagedJob(); job.roleID = AgentRoleID.developer
    #expect(job.executionProfile(project: own, catalog: catalog, sharedRoots: []).commandSandbox?.sshTargets == nil)
}

@Test func sshAddOnBelongsToOneInteractiveChatAndLeavesWithItsPrerequisites() {
    var own = sshProject(); own.chatRoleID = AgentRoleID.developer
    var chat = Chat(id: "c", projectID: own.id, title: "t", model: "m")
    chat.roleID = AgentRoleID.developer; chat.roleAddOns = ["mail", "ssh"]
    #expect(chat.resolvedAddOns(in: own) == [.mail, .ssh] && chat.resolvedAddOns(in: own, catalog: catalog) == [.mail, .ssh])
    #expect(chat.permissions(in: own, catalog: catalog, sharedRoots: []).commandSandbox?.sshTargets == [sshTarget])

    let blocked: [(String, (inout Chat, inout Project) -> Void)] = [
        ("handoff", { chat, _ in chat.handoffParentChatID = "parent" }), ("plan step", { chat, _ in chat.handoffPlanRef = .init(planID: "p", stepID: "s") }),
        ("scheduled record", { chat, _ in chat.scheduledRecord = UUID() }),
        ("coordinator", { chat, _ in chat.coordinator = true }), ("audit", { chat, _ in chat.autonomyRoleKind = .unknown }),
        ("reader", { chat, _ in chat.roleID = AgentRoleID.reader }), ("editor", { chat, _ in chat.roleID = AgentRoleID.editor }),
        ("operator", { chat, _ in chat.roleID = AgentRoleID.fullOperator }),
        ("worker", { chat, _ in chat.roleID = AgentRoleID.autonomyBacklogWorker }), ("unknown worker", { chat, _ in chat.roleID = "autonomy-future" }),
        ("project default", { chat, project in chat.roleAddOns = nil; project.chatRoleAddOns = ["mail", "ssh"] }),
        ("no targets", { _, project in project.sshTargets = nil }), ("bad target", { _, project in project.sshTargets?[0].keyName = "config" }),
        ("sandbox off", { _, project in project.commandSandbox = false }),
    ]
    for (name, change) in blocked {
        var other = chat, project = own
        change(&other, &project)
        #expect(!other.resolvedAddOns(in: project).contains(.ssh) && !other.resolvedAddOns(in: project, catalog: catalog).contains(.ssh), "\(name)")
        #expect(other.permissions(in: project, catalog: catalog, sharedRoots: []).commandSandbox?.sshTargets == nil, "\(name)")
    }
    // A custom role is judged by the catalog; callers without one leave the check to the profile.
    var custom = AgentRole(id: "mine", titleRU: "", titleEN: "", summaryRU: "", summaryEN: "", profile: preset(AgentRoleID.developer).profile, builtin: false)
    chat.roleID = "mine"
    #expect(chat.resolvedAddOns(in: own).contains(.ssh) && chat.resolvedAddOns(in: own, catalog: .init(custom: [custom])).contains(.ssh))
    custom.profile.network = false
    #expect(!chat.resolvedAddOns(in: own, catalog: .init(custom: [custom])).contains(.ssh) && custom.profile(for: own, addOns: [.ssh]).commandSandbox?.sshTargets == nil)
}

@Test func handoffsAndStoredPlansDropTheSSHAddOn() throws {
    #expect(RoleAddOn.projectDefaultCases == [.mail, .userChrome])
    #expect(HandoffPlanAutoAdvance.normalizedRoleAddOns(["ssh"]) == [])
    #expect(HandoffPlanAutoAdvance.normalizedRoleAddOns(["ssh", "userChrome", "mail"]) == ["mail", "userChrome"])
    #expect(HandoffPlanAutoAdvance.normalizedRoleAddOns(nil) == nil)
    for language in [AppLanguage.russian, .english] { #expect(!RoleAddOn.ssh.title(language: language).isEmpty) }
    #expect(RoleAddOn.ssh.summary(language: .russian) != RoleAddOn.ssh.summary(language: .english))
}

@Test func anEmptyTargetListIsNeverEncodedSoPlanDigestsStay() throws {
    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
    var sandbox = AgentPermissionProfile.CommandSandbox(read: ["/a"], write: [], sshTargets: [])
    let plain = try encoder.encode(AgentPermissionProfile.CommandSandbox(read: ["/a"], write: []))
    #expect(sandbox.sshTargets == nil)
    sandbox.sshTargets = [sshTarget]
    #expect(try JSONDecoder().decode(AgentPermissionProfile.CommandSandbox.self, from: encoder.encode(sandbox)) == sandbox)
    sandbox.sshTargets = []
    #expect(try encoder.encode(sandbox) == plain && !String(decoding: plain, as: UTF8.self).contains("sshTargets"))
}

@Test func theAgentLearnsAboutSSHOnlyWithActiveTargetsUnderTheBoundary() throws {
    let profile = preset(AgentRoleID.developer).profile(for: sshProject(), addOns: [.ssh])
    func prompt(boundary: Bool, targets: [AgentPermissionProfile.SSHTarget]) throws -> String {
        let args = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: profile, model: "", effort: nil, boundary: boundary, sshTargets: targets)
        return value(after: "--append-system-prompt", in: args) ?? ""
    }
    #expect(try prompt(boundary: true, targets: [sshTarget]).contains("SSH access in this chat") && prompt(boundary: true, targets: [sshTarget]).contains("`deploy@a.example.com`"))
    #expect(try !prompt(boundary: true, targets: []).contains("SSH access") && !prompt(boundary: false, targets: [sshTarget]).contains("SSH access"))
    func codex(boundary: Bool, targets: [AgentPermissionProfile.SSHTarget]) -> String {
        CodexClient.developerGuidance(boundary: boundary, shellEnabled: true, scheduled: false, browserAttached: false, userChromeAttached: false, chatDirectory: nil, sshTargets: targets)
    }
    #expect(codex(boundary: true, targets: [sshTarget]).contains("SSH access in this chat"))
    #expect(!codex(boundary: true, targets: []).contains("SSH access") && !codex(boundary: false, targets: [sshTarget]).contains("SSH access"))
}
