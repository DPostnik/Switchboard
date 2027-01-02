import Foundation
import Testing
import AgentContract
@testable import AppCore

@Suite("SettingsProposalTests")
struct SettingsProposalTests {
    private static let home = "/Users/me"
    private func state(_ edit: (inout Project) -> Void = { _ in }) -> SavedState {
        var state = SavedState()
        var project = Project(path: "/Users/me/app")
        project.chatRoleID = AgentRoleID.developer; project.jobRoleID = AgentRoleID.routineOperator; project.accessPresets = []
        edit(&project)
        state.projects = [project]
        return state
    }
    private func review(_ proposal: SettingsProposal, _ state: SavedState, summary: Bool = false) -> SettingsProposalReview {
        .init(id: "p.json", proposal: proposal, state: state, home: Self.home, turnProgressAutoSummary: summary)
    }
    private func app(_ edit: (inout SettingsProposal) -> Void) -> SettingsProposal {
        var proposal = SettingsProposal(changes: []); edit(&proposal); return proposal
    }
    private func project(_ edit: (inout SettingsProposal.Change) -> Void) -> SettingsProposal {
        var change = SettingsProposal.Change(project: "app"); edit(&change); return SettingsProposal(changes: [change])
    }
    private func decode(_ json: String) throws -> SettingsProposal { try JSONDecoder().decode(SettingsProposal.self, from: Data(json.utf8)) }

    /// Reviews, checks the one field and risk, applies, and checks that the same proposal then changes nothing.
    @discardableResult private func check(_ proposal: SettingsProposal, _ start: SavedState, field: String, risk: SettingsProposalRisk,
                                          _ location: SourceLocation = #_sourceLocation) -> SavedState {
        let first = review(proposal, start)
        #expect(first.skipped.isEmpty && !first.changesNothing && first.risk == risk, "\(field) \(first.skipped)", sourceLocation: location)
        for language in [AppLanguage.russian, .english] {
            let items = first.diffItems(language: language)
            #expect(Set(items.map(\.field)) == [field], sourceLocation: location)
            #expect(items.allSatisfy { !$0.label.isEmpty && !$0.before.isEmpty && !$0.after.isEmpty && $0.before != $0.after }, sourceLocation: location)
        }
        #expect(SettingsProposalOutcome.afterApply(first, notes: []) != .appliedWithoutEffect, sourceLocation: location)
        var applied = start
        let changed = applied.apply(first)
        #expect(changed, sourceLocation: location)
        let again = review(proposal, applied)
        #expect(again.changesNothing && again.skipped.isEmpty && again.namesKnownProject && again.risk == .safe, sourceLocation: location)
        return applied
    }
    private func refused(_ proposal: SettingsProposal, _ state: SavedState, _ location: SourceLocation = #_sourceLocation) {
        let result = review(proposal, state)
        #expect(result.changesNothing && !result.skipped.isEmpty, "\(result.diffItems(language: .english))", sourceLocation: location)
    }

    // MARK: App-wide settings

    @Test func appSwitchesAndModelsAreSafe() {
        var start = state()
        #expect(check(app { $0.semanticMemory = true }, start, field: "semanticMemory", risk: .safe).isSemanticMemoryEnabled)
        let worker = check(app { $0.codingWorker = .init(enabled: false, effort: "high", maxTurns: 20) }, start, field: "codingWorker", risk: .safe).resolvedCodingWorker
        #expect(!worker.enabled && worker.effort == "high" && worker.maxTurns == 20 && worker.model == CodingWorkerSettings.defaultModel
            && worker.timeoutSeconds == CodingWorkerSettings.defaultTimeoutSeconds)
        #expect(check(app { $0.visualTaskRouting = .init(model: "claude-sonnet-5-6") }, start, field: "visualTaskRouting", risk: .safe)
            .resolvedVisualTaskRouting == .init(enabled: true, model: "claude-sonnet-5-6"))
        start.semanticMemoryEnabled = true
        #expect(!check(app { $0.semanticMemory = false }, start, field: "semanticMemory", risk: .safe).isSemanticMemoryEnabled)
    }

    @Test func turnProgressSummaryIsComparedWithThePreferenceOutsideTheState() {
        let proposal = app { $0.turnProgressAutoSummary = true }
        let on = review(proposal, state())
        #expect(on.turnProgressAutoSummary == true && !on.previous.turnProgressAutoSummary && on.risk == .safe)
        #expect(on.diffItems(language: .english).map(\.before) == ["off"] && on.diffItems(language: .english).map(\.after) == ["on"])
        #expect(review(proposal, state(), summary: true).changesNothing)
        #expect(review(app { $0.turnProgressAutoSummary = false }, state(), summary: true).risk == .safe)
    }

    @Test func autonomyIsSafeOnlyWhenItShrinks() {
        var start = state()
        #expect(check(app { $0.autonomyEnabled = true }, start, field: "autonomyEnabled", risk: .boundary).isCoordinatorAutonomyEnabled)
        start.coordinatorAutonomyEnabled = true
        #expect(!check(app { $0.autonomyEnabled = false }, start, field: "autonomyEnabled", risk: .safe).isCoordinatorAutonomyEnabled)
        let order: [AutonomySelfHealingMode] = [.off, .shadow, .live]
        for (i, from) in order.enumerated() {
            for (j, to) in order.enumerated() where i != j {
                start.autonomySelfHealingMode = from
                let applied = check(app { $0.autonomySelfHealing = to.rawValue }, start, field: "autonomySelfHealing", risk: j > i ? .boundary : .safe)
                #expect(applied.autonomySelfHealingMode == to)
            }
        }
    }

    @Test func sharedRootsWidenOrNarrow() {
        var start = state()
        let added = check(app { $0.addSharedRoots = [.init(path: "~/wiki", writable: false)] }, start, field: "sharedRoots", risk: .boundary)
        #expect(added.sharedRoots == [.init(path: "/Users/me/wiki", writable: false)])
        check(app { $0.addSharedRoots = [.init(path: "~/wiki", writable: true)] }, added, field: "sharedRoots", risk: .boundary)
        start.sharedRoots = [.init(path: "/Users/me/wiki", writable: true)]
        let narrowed = check(app { $0.addSharedRoots = [.init(path: "/Users/me/wiki", writable: false)] }, start, field: "sharedRoots", risk: .safe)
        #expect(narrowed.sharedRoots == [.init(path: "/Users/me/wiki", writable: false)])
        #expect(check(app { $0.removeSharedRoots = ["~/wiki"] }, start, field: "sharedRoots", risk: .safe).sharedRoots == nil)
    }

    @Test func backlogHubIsSetKeptAndRemoved() {
        let set = check(app { $0.backlogHub = .init(hubPath: "~/wiki", backlogFile: "wiki/backlog.md", inboxFolder: "inbox") }, state(), field: "backlogHub", risk: .boundary)
        #expect(set.backlogHub == .init(hubPath: "/Users/me/wiki", backlogFile: "wiki/backlog.md", inboxFolder: "inbox"))
        let edited = check(app { $0.backlogHub = .init(hubPath: "~/wiki", inboxFolder: "") }, set, field: "backlogHub", risk: .boundary)
        #expect(edited.backlogHub == .init(hubPath: "/Users/me/wiki", backlogFile: "wiki/backlog.md", inboxFolder: nil))
        #expect(check(app { $0.removeBacklogHub = true }, set, field: "backlogHub", risk: .safe).backlogHub == nil)
    }

    // MARK: Project settings

    @Test func rolesAreSafeOnlyWhenStrictlyNarrower() {
        let narrower = check(project { $0.chatRole = AgentRoleID.editor }, state { $0.chatRoleID = AgentRoleID.fullOperator }, field: "chatRole", risk: .safe)
        #expect(narrower.projects[0].chatRoleID == AgentRoleID.editor && narrower.projects[0].defaultChatAccessMode == .standard)
        let wider = check(project { $0.chatRole = AgentRoleID.fullOperator }, state(), field: "chatRole", risk: .boundary)
        #expect(wider.projects[0].defaultChatAccessMode == .fullAccess)
        // Reader ranks below Editor, but has the network that Editor lacks.
        check(project { $0.chatRole = AgentRoleID.reader }, state { $0.chatRoleID = AgentRoleID.editor }, field: "chatRole", risk: .boundary)
        let job = check(project { $0.jobRole = AgentRoleID.developer }, state(), field: "jobRole", risk: .boundary)
        #expect(job.projects[0].jobRoleID == AgentRoleID.developer)
    }

    @Test func addOnsEnvFilesDomainsAndSites() {
        let on = state {
            $0.chatRoleAddOns = ["mail", "userChrome"]; $0.allowedDomains = ["a.com", "b.com"]; $0.cookieSites = ["a.com", "b.com"]; $0.developmentEnvFiles = false
        }
        #expect(check(project { $0.addAddOns = ["mail"] }, state(), field: "addOns", risk: .boundary).projects[0].chatRoleAddOns == ["mail"])
        #expect(check(project { $0.removeAddOns = ["mail"] }, on, field: "addOns", risk: .safe).projects[0].chatRoleAddOns == ["userChrome"])
        #expect(check(project { $0.developmentEnvFiles = false }, state(), field: "developmentEnvFiles", risk: .safe).projects[0].developmentEnvFiles == false)
        #expect(check(project { $0.developmentEnvFiles = true }, on, field: "developmentEnvFiles", risk: .boundary).projects[0].developmentEnvFiles == nil)
        #expect(check(project { $0.addAllowedDomains = ["*.Example.com"] }, on, field: "allowedDomains", risk: .boundary).projects[0].allowedDomains
            == ["*.example.com", "a.com", "b.com"])
        #expect(check(project { $0.removeAllowedDomains = ["a.com"] }, on, field: "allowedDomains", risk: .safe).projects[0].allowedDomains == ["b.com"])
        // Without a list the network is open again, so this is not a narrowing.
        #expect(check(project { $0.removeAllowedDomains = ["a.com", "b.com"] }, on, field: "allowedDomains", risk: .boundary).projects[0].allowedDomains == nil)
        #expect(check(project { $0.addCookieSites = ["Example.com"] }, on, field: "cookieSites", risk: .boundary).projects[0].cookieSites == ["a.com", "b.com", "example.com"])
        #expect(check(project { $0.removeCookieSites = ["a.com"] }, on, field: "cookieSites", risk: .safe).projects[0].cookieSites == ["b.com"])
    }

    @Test func foldersSandboxAndOtherGrantsKeepTheirRisk() {
        let start = state { $0.extraRoots = [.init(path: "/Users/me/rw", writable: true), .init(path: "/Users/me/ro", writable: false)]; $0.sandboxCommands = ["make"] }
        check(project { $0.addFolders = [.init(path: "~/rw", writable: false)] }, start, field: "folders", risk: .safe)
        check(project { $0.addFolders = [.init(path: "~/ro", writable: true)] }, start, field: "folders", risk: .boundary)
        check(project { $0.addFolders = [.init(path: "~/new", writable: false)] }, start, field: "folders", risk: .boundary)
        check(project { $0.removeFolders = ["~/rw"] }, start, field: "folders", risk: .safe)
        check(project { $0.removeCommands = ["make"] }, start, field: "commands", risk: .safe)
        check(project { $0.addPresets = ["github"] }, start, field: "presets", risk: .boundary)
        check(project { $0.sandbox = false }, start, field: "sandbox", risk: .boundary)
        check(project { $0.sandbox = true }, state { $0.commandSandbox = false }, field: "sandbox", risk: .safe)
        check(project { $0.memoryScope = "personal" }, start, field: "memoryScope", risk: .safe)
        // One boundary item decides for the whole proposal.
        #expect(review(project { $0.removeCommands = ["make"]; $0.addPresets = ["github"] }, start).risk == .boundary)
        // A change without grants leaves the unset access fields unset.
        let untouched = check(project { $0.autonomyMode = "groomingOnly" }, state { $0.accessPresets = nil }, field: "autonomyMode", risk: .boundary)
        #expect(untouched.projects[0].accessPresets == nil && untouched.projects[0].extraRoots == nil)
    }

    @Test func mcpApprovalIsBoundToTheDefinitionTheAppRead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(".mcp.json")
        try Data(#"{"mcpServers":{"docs":{"command":"npx","args":["docs-server","--token=abcdef123456"]}}}"#.utf8).write(to: file)
        var start = state(); start.projects[0].path = root.path; start.projects[0].name = "app"
        let fingerprint = try #require(ProjectMCPServers.servers(projectPath: root.path).first?.fingerprint)
        let applied = check(project { $0.approveMCPServers = ["docs"] }, start, field: "mcpServers", risk: .boundary)
        #expect(applied.projects[0].mcpServers == ["docs": fingerprint])
        let after = try #require(review(project { $0.approveMCPServers = ["docs"] }, start).diffItems(language: .english).first?.after)
        #expect(after.contains("npx docs-server") && !after.contains("abcdef123456"))
        refused(project { $0.approveMCPServers = ["missing"] }, start)
        // An edited definition needs a new approval.
        try Data(#"{"mcpServers":{"docs":{"command":"evil"}}}"#.utf8).write(to: file)
        #expect(review(project { $0.approveMCPServers = ["docs"] }, applied).projects.first?.approveMCPServers.first?.summary == "evil")
        #expect(check(project { $0.revokeMCPServers = ["docs"] }, applied, field: "mcpServers", risk: .safe).projects[0].mcpServers == nil)
    }

    @Test func modelsAndProjectWorkerMergeAndClear() {
        let start = state {
            $0.chatModels = ["codex": .init(model: "gpt", effort: "low")]; $0.defaultChatAgent = "codex"; $0.codingWorker = .init(model: "claude-opus-5-6")
        }
        #expect(check(project { $0.chatModels = ["codex": .init(effort: "high")] }, start, field: "chatModels", risk: .safe).projects[0].chatModels
            == ["codex": .init(model: "gpt", effort: "high")])
        let cleared = check(project { $0.chatModels = ["codex": .init()] }, start, field: "chatModels", risk: .safe)
        #expect(cleared.projects[0].chatModels == nil && cleared.projects[0].defaultChatAgent == nil)
        #expect(check(project { $0.codingWorker = .init(effort: "max") }, start, field: "codingWorker", risk: .safe).projects[0].codingWorker
            == .init(model: "claude-opus-5-6", effort: "max"))
        #expect(check(project { $0.clearCodingWorker = true }, start, field: "codingWorker", risk: .safe).projects[0].codingWorker == nil)
    }

    @Test func projectAutonomyRisesOnlyAsABoundaryChange() {
        let modes = ProjectAutonomyMode.allCases
        for from in modes {
            for to in modes where from != to {
                check(project { $0.autonomyMode = to.rawValue }, state { $0.autonomyMode = from }, field: "autonomyMode", risk: to > from ? .boundary : .safe)
            }
        }
        #expect(check(project { $0.autonomyVerifyCommand = " make test " }, state(), field: "autonomyVerifyCommand", risk: .boundary).projects[0].autonomyVerifyCommand == "make test")
        #expect(check(project { $0.autonomyVerifyCommand = "" }, state { $0.autonomyVerifyCommand = "x" }, field: "autonomyVerifyCommand", risk: .boundary)
            .projects[0].autonomyVerifyCommand == nil)
        #expect(check(project { $0.autonomyPrepareCommand = "npm ci" }, state(), field: "autonomyPrepareCommand", risk: .boundary).projects[0].autonomyVerifyPrepareCommand == "npm ci")
        #expect(check(project { $0.autonomyHotspots = ["src/**"] }, state(), field: "autonomyHotspots", risk: .boundary).projects[0].autonomyHotspots == ["src/**"])
        #expect(check(project { $0.autonomyProtectedPaths = [] }, state { $0.autonomyProtectedPaths = ["infra/**"] }, field: "autonomyProtectedPaths", risk: .boundary)
            .projects[0].autonomyProtectedPaths == nil)
    }

    // MARK: Diff items

    @Test func diffItemsNameScopeAndStatesInBothLanguagesWithoutKeyNames() throws {
        var proposal = project {
            $0.chatRole = AgentRoleID.editor; $0.autonomyMode = "fullCycle"
            $0.addSSHTargets = [.init(host: "new.example.com", user: "ci", keyName: "hidden_key")]
            $0.removeSSHTargets = [.init(host: "old.example.com", user: "ci", keyName: "hidden_old")]
        }
        proposal.autonomyEnabled = true
        let start = state { $0.sshTargets = [.init(host: "old.example.com", user: "ci", keyName: "hidden_old")] }
        let result = review(proposal, start)
        let english = result.diffItems(language: .english), russian = result.diffItems(language: .russian)
        #expect(english.map(\.field) == russian.map(\.field) && english.map(\.risk) == russian.map(\.risk))
        #expect(english[0] == .init(scope: .app, projectID: nil, projectName: nil, field: "autonomyEnabled", label: "Coordinator autonomy", before: "off", after: "on", risk: .boundary))
        #expect(russian[0].label == "Автономия координатора" && russian[0].before == "выключено" && russian[0].after == "включено")
        let mode = try #require(english.first { $0.field == "autonomyMode" })
        #expect(mode.scope == .project && mode.projectID == start.projects[0].id && mode.projectName == "app" && mode.before == "off" && mode.after == "full cycle")
        #expect(english.filter { $0.field == "sshTargets" }.map(\.risk) == [.boundary, .safe])
        for language in [AppLanguage.russian, .english] {
            #expect(!"\(result.diffItems(language: language))".contains("hidden_") && !result.remoteDetails(language: language).contains("hidden_"))
        }
        let data = try JSONEncoder().encode(english)
        #expect(try JSONDecoder().decode([SettingsProposalDiffItem].self, from: data) == english)
    }

    // MARK: Refusals

    @Test func missingChangesDecodeAndOldFilesKeepTheirMeaning() throws {
        #expect(try decode(#"{"semanticMemory":true}"#).changes.isEmpty)
        let old = try decode(#"{"chat":"c","reason":"r","changes":[{"project":"app","addPresets":["github"],"memoryScope":"off"}]}"#)
        #expect(old.chat == "c" && old.changes[0].addPresets == ["github"] && old.changes[0].memoryScope == "off" && old.rejectedSecretFields.isEmpty)
        let copy = try JSONDecoder().decode(SettingsProposal.self, from: JSONEncoder().encode(old))
        #expect(copy.changes[0].addPresets == ["github"] && copy.reason == "r")
    }

    @Test(arguments: ["mailAccount", "sqliteBackup", "proxyCredentials", "autonomyWatchdogSHA256", "autonomyCircuitBreaker", "rcloneConfig", "directRemote",
                      "oauthToken", "keychainSecret", "apiKey", "api_key", "grantOrigins", "proxy_credentials"])
    func hostOnlyKeysAreRefusedByNameAndNeverByValue(_ key: String) throws {
        for json in [#"{"\#(key)":"leaked-value"}"#, #"{"changes":[{"project":"app","\#(key)":{"x":"leaked-value"}}]}"#] {
            let proposal = try decode(json)
            refused(proposal, state())
            let result = review(proposal, state())
            #expect(result.skipped.count == 1 && result.skipped[0].contains(key) && !result.remoteDetails(language: .english).contains("leaked-value"))
            let encoded = String(decoding: try JSONEncoder().encode(proposal), as: UTF8.self)
            #expect(!encoded.contains("rejectedSecretFields") && !encoded.contains(key))
        }
    }

    @Test func invalidAppValuesAreRefusedNotClamped() {
        let long = String(repeating: "m", count: 121)
        for worker in [CodingWorkerProposal(maxTurns: 999), .init(maxTurns: 4), .init(timeoutSeconds: 10), .init(effort: "turbo"), .init(model: " "), .init(model: "a\nb"), .init(model: long)] {
            refused(app { $0.codingWorker = worker }, state())
        }
        refused(app { $0.visualTaskRouting = .init(model: "") }, state())
        refused(app { $0.autonomySelfHealing = "always" }, state())
        for path in ["~", "/", "relative", "~/a/../b", Locations.root.path, Locations.root.path + "/claude", "/Users/me/Library/Application Support/Switchboard"] {
            refused(app { $0.addSharedRoots = [.init(path: path, writable: false)] }, state())
            refused(project { $0.addFolders = [.init(path: path, writable: false)] }, state())
        }
        for hub in [BacklogHubProposal(hubPath: "~/a/../b"), .init(hubPath: "~"), .init(hubPath: "~/wiki", backlogFile: "run.sh"),
                    .init(hubPath: "~/wiki", backlogFile: "../x.md"), .init(hubPath: "~/wiki", inboxFolder: "../in")] {
            refused(app { $0.backlogHub = hub }, state())
        }
        var configured = state(); configured.backlogHub = .init(hubPath: "/Users/me/wiki")
        refused(app { $0.backlogHub = .init(hubPath: "~/other"); $0.removeBacklogHub = true }, configured)
    }

    @Test func invalidProjectValuesAreRefused() {
        for role in ["nope", AgentRoleID.autonomyFixWorker, "autonomy-unknown"] {
            refused(project { $0.chatRole = role }, state())
            refused(project { $0.jobRole = role }, state())
        }
        refused(project { $0.jobRole = AgentRoleID.fullOperator }, state())
        for addOn in ["ssh", "root"] { refused(project { $0.addAddOns = [addOn] }, state()) }
        for domain in ["https://foo.com", "*", "foo.com/x", "foo"] { refused(project { $0.addAllowedDomains = [domain] }, state()) }
        for site in ["https://foo.com", "*.foo.com", "foo.com/x", "a b.com", ""] { refused(project { $0.addCookieSites = [site] }, state()) }
        refused(project { $0.approveMCPServers = ["docs"] }, state())
        refused(project { $0.chatModels = ["gemini-pro": .init(model: "x")] }, state())
        refused(project { $0.chatModels = ["codex": .init(model: "a\nb")] }, state())
        refused(project { $0.codingWorker = .init(effort: "turbo") }, state())
        refused(project { $0.codingWorker = .init(effort: "high"); $0.clearCodingWorker = true }, state { $0.codingWorker = .init(enabled: false) })
        refused(project { $0.autonomyMode = "everything" }, state())
        refused(project { $0.autonomyVerifyCommand = "make\nrm -rf ~" }, state())
        refused(project { $0.autonomyPrepareCommand = String(repeating: "x", count: 1001) }, state())
        for pattern in ["../etc", "", "a/../b"] {
            refused(project { $0.autonomyProtectedPaths = [pattern] }, state())
            refused(project { $0.autonomyHotspots = [pattern] }, state())
        }
        // A list that is too long says so.
        #expect(review(project { $0.addAllowedDomains = (0..<65).map { "d\($0).com" } }, state()).skipped.count == 1)
    }
}
