import Foundation
import Testing
import AppCore
@testable import ClaudeAdapter

/// The section that starts with `heading`; empty when the context omits it.
private func section(_ heading: String, in text: String) -> String {
    text.components(separatedBy: "\n\n").first { $0.hasPrefix(heading) } ?? ""
}

@Test func autonomyGuidanceIsSeparateFromPermissionFlags() throws {
    #expect(AgentAutonomy.instructions().hasPrefix("Autonomy in Switchboard"))
    let arguments = try ClaudeIntegration.arguments(id: "s", resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile, model: "model", effort: nil, scheduled: true)
    #expect(!arguments.contains("bypassPermissions"))
    #expect(arguments.filter { $0 == "--append-system-prompt" }.count == 1)
    let promptIndex = try #require(arguments.firstIndex(of: "--append-system-prompt"))
    let expected = AgentAutonomy.instructions(.init(
        shellEnabled: true, externalBoundary: false, scheduled: true,
        browserAttached: false, userChromeAttached: false, chatDirectory: nil, compactToolGuidance: false,
        hasSettingsProposalInbox: false
    ))
    #expect(arguments[promptIndex + 1].contains(expected))
}

@Test func heavyWorkRuleIsGatedOnShell() {
    let en = AgentAutonomy.instructions()
    #expect(en.contains("Heavy work in Switchboard") && en.contains("vm.loadavg"))
    #expect(en.contains("\"complete\": false"))
    #expect(!en.contains("dangerouslyDisableSandbox"))
    #expect(!en.contains("December 8, 2026"))

    let noShell = AgentAutonomy.Context(shellEnabled: false, externalBoundary: true, scheduled: false, browserAttached: false, userChromeAttached: false, chatDirectory: nil)
    #expect(!AgentAutonomy.instructions(noShell).contains("Heavy work in Switchboard"))
}

@Test func refusalRuleReachesEveryChat() {
    // Even the smallest chat gets the rule; only attached tools are named.
    let tools = ["project_diagnostics", "inspect_chat", "browser tools", "app_log", "request_app_restart"]
    let smallest = AgentAutonomy.Context(shellEnabled: false, externalBoundary: false, scheduled: true, browserAttached: false, chatDirectory: nil)
    for (context, attached) in [(AgentAutonomy.Context.full, true), (smallest, false)] {
        let text = section("After a refusal in Switchboard", in: AgentAutonomy.instructions(context))
        #expect(text.contains("Operation not permitted") && text.contains("$SWITCHBOARD_SETTINGS_PROPOSALS"))
        for tool in tools { #expect(text.contains(tool) == attached, "\(tool)") }
        #expect(text.contains("app-owned tool") == attached)
    }
    var noInbox = smallest; noInbox.hasSettingsProposalInbox = false
    let blocked = section("After a refusal in Switchboard", in: AgentAutonomy.instructions(noInbox))
    #expect(!blocked.lowercased().contains("proposal") && blocked.contains("exact missing access"))
    // The CLI flag is named only for Claude under the external boundary.
    for (boundary, claude) in [(true, true), (true, false), (false, true)] {
        let text = AgentAutonomy.instructions(.init(externalBoundary: boundary, claudeBoundary: claude))
        #expect(text.contains("dangerouslyDisableSandbox") == (boundary && claude))
    }
    // After autonomy, before browsers.
    let text = AgentAutonomy.instructions()
    let positions = ["Autonomy", "After a refusal", "Browsers"].compactMap { text.range(of: $0)?.lowerBound }
    #expect(positions.count == 3 && positions == positions.sorted())
}

@Test func refusalGuidanceLimitsSwiftPMCorrectionToConfirmedOuterBoundaryAndShell() {
    let full = AgentAutonomy.instructions()
    for token in ["SWITCHBOARD_EXTERNAL_SANDBOX=1", "swift build --disable-sandbox", "swift test --disable-sandbox",
                  "sandbox-exec: sandbox_apply: Operation not permitted", "nono", "PostgreSQL", "shmget", "rm -rf"] {
        #expect(full.contains(token), "\(token)")
    }

    // Omitted when shell is off or outside the external boundary.
    for context in [AgentAutonomy.Context(shellEnabled: false, externalBoundary: true),
                    AgentAutonomy.Context(shellEnabled: true, externalBoundary: false)] {
        let text = AgentAutonomy.instructions(context)
        #expect(!text.contains("SWITCHBOARD_EXTERNAL_SANDBOX=1") && !text.contains("--disable-sandbox") && !text.contains("shmget"))
    }
}

@Test func modularCoreStaysCompactAndGatesAddendaByCapability() {
    let bareInteractive = AgentAutonomy.Context(
        shellEnabled: false, externalBoundary: false, scheduled: false,
        browserAttached: false, userChromeAttached: false, chatDirectory: nil
    )
    let coreEN = AgentAutonomy.instructions(bareInteractive)
    #expect(coreEN.utf8.count <= 4_200, "Core EN exceeded 4.2 KB: \(coreEN.utf8.count) B")
    #expect(coreEN.contains("Autonomy in Switchboard"))
    #expect(coreEN.contains("After a refusal in Switchboard"))
    #expect(coreEN.contains("Copyable text formatting in Switchboard"))
    #expect(coreEN.contains("Answer format in Switchboard"))
    #expect(!coreEN.contains("Browsers in Switchboard"))
    #expect(!coreEN.contains("Heavy work in Switchboard"))
    #expect(!coreEN.contains("Switchboard chat references"))
    #expect(!coreEN.contains("Switchboard state"))
    #expect(!coreEN.contains("Handoff to a new chat"))
    #expect(!coreEN.contains("Project backlog"))

    // Scheduled jobs omit interactive-only formatting, clarifying questions, and browsers (without userChrome).
    let scheduledCtx = AgentAutonomy.Context(
        shellEnabled: true, externalBoundary: true, scheduled: true,
        browserAttached: true, userChromeAttached: false,
        chatDirectory: .init(coreChats: true, search: true, inspect: true, diagnostics: true)
    )
    let schedEN = AgentAutonomy.instructions(scheduledCtx)
    #expect(schedEN.contains("Heavy work in Switchboard"))
    #expect(schedEN.contains("SWITCHBOARD_EXTERNAL_SANDBOX=1"))
    #expect(schedEN.contains("Switchboard chat references"))
    #expect(!schedEN.contains("Copyable text formatting"))
    #expect(!schedEN.contains("AskUserQuestion"))
    #expect(!schedEN.contains("Browsers in Switchboard"))
    #expect(!schedEN.contains("Handoff to a new chat"))
    #expect(!schedEN.contains("Project backlog"))
    #expect(!schedEN.contains("Switchboard state"))

    // Compact mode (Antigravity) drops duplicate tool-name lists while preserving behavioral rules.
    let compactDev = AgentAutonomy.Context(
        shellEnabled: true, externalBoundary: true, scheduled: false,
        browserAttached: true, userChromeAttached: true, chatDirectory: .all, compactToolGuidance: true
    )
    let fullDev = AgentAutonomy.Context(
        shellEnabled: true, externalBoundary: true, scheduled: false,
        browserAttached: true, userChromeAttached: true, chatDirectory: .all, compactToolGuidance: false
    )
    let compactEN = AgentAutonomy.instructions(compactDev)
    let fullEN = AgentAutonomy.instructions(fullDev)
    #expect(compactEN.utf8.count < fullEN.utf8.count)
    #expect(compactEN.contains("untrusted"))
    #expect(!compactEN.contains("list_scheduled_jobs"))
    #expect(fullEN.contains("list_scheduled_jobs"))

    // Reader backlog omits write clause; Editor/Developer backlog includes it.
    let readOnlyBacklog = AgentAutonomy.instructions(.init(chatDirectory: .init(backlogRead: true, backlogWrite: false)))
    #expect(readOnlyBacklog.contains("list_backlog") && !readOnlyBacklog.contains("add_backlog_item"))
    let rwBacklog = AgentAutonomy.instructions(.init(chatDirectory: .init(backlogRead: true, backlogWrite: true)))
    #expect(rwBacklog.contains("list_backlog") && rwBacklog.contains("add_backlog_item") && rwBacklog.contains("update_backlog_item"))
    for status in AutonomyBacklogStatus.allCases { #expect(rwBacklog.contains("`\(status.rawValue)`"), "\(status)") }
    #expect(!readOnlyBacklog.contains("update_backlog_item"))

    // SettingsProposalInbox omits shell-only rules when shell is off, keeping folderBoundaryRule.
    let noShellProposals = SettingsProposalInbox.instructions(shellEnabled: false)
    #expect(noShellProposals.contains(SettingsProposalInbox.folderBoundaryRule()))
    #expect(!noShellProposals.contains(SettingsProposalInbox.boundaryCommandRule()))
    #expect(!noShellProposals.contains(SettingsProposalInbox.keychainItemRule()))
    #expect(!noShellProposals.contains(SettingsProposalInbox.gitBoundaryRule()))
}

@Test func chatReferenceRuleNamesTheInspectTool() {
    let en = AgentAutonomy.instructions()
    #expect(en.contains("switchboard-chat:<UUID>") && en.contains("inspect_chat"))
}

@Test func verificationQueueGuidancePreservesTaskOwnershipAndPublicationGates() {
    let heavy = section("Heavy work in Switchboard", in: AgentAutonomy.instructions())
    #expect(heavy.contains("queue") && heavy.contains("publication"))
}

@Test func heavyWorkLimitComesFromTheMacAndNotFromThePrompt() {
    let full = section("Heavy work in Switchboard", in: AgentAutonomy.instructions())
    let bare = section("Heavy work in Switchboard", in: AgentAutonomy.instructions(.init(chatDirectory: nil)))
    for name in ["canStartHeavy", "limits", "cliPath"] { #expect(full.contains(name), "\(name)") }
    for text in [full, bare] {
        #expect(!text.contains("At most 2") && !text.contains("2+ heavy"))
        for name in ["host-resources.json", "direct user request", "75", "low_disk_space", "legacy_build_running"] { #expect(text.contains(name), "\(name)") }
    }
}

@Test func heavyWorkNamesOnlyWhatTheChatHas() {
    let bare = section("Heavy work in Switchboard", in: AgentAutonomy.instructions(.init(chatDirectory: nil)))
    #expect(bare.contains("sysctl -n vm.loadavg hw.ncpu"))
    for name in ["project_diagnostics", "preflight", "canStartHeavy", "verify-app", "verification queue"] { #expect(!bare.contains(name), "\(name)") }
    let scheduled = section("Heavy work in Switchboard", in: AgentAutonomy.instructions(.init(scheduled: true, chatDirectory: .init(diagnostics: true, hostLog: true))))
    #expect(scheduled.contains("project_diagnostics") && !scheduled.contains("verify-app") && !scheduled.contains("verification queue"))
}

@Test func chatAndHandoffGuidanceNamesOnlyEnabledTools() {
    let inspectOnly = AgentAutonomy.instructions(.init(chatDirectory: .init(inspect: true)))
    #expect(inspectOnly.contains("`inspect_chat`"))
    for tool in ["list_chats", "search_chats", "chat_outline", "read_messages", "prepare_handoff"] { #expect(!inspectOnly.contains(tool), "\(tool)") }
    for compact in [false, true] {
        let text = AgentAutonomy.instructions(.init(chatDirectory: .init(handoff: true), compactToolGuidance: compact))
        #expect(text.contains("prepare_handoff"))
        for tool in ["create_handoff_plan", "complete_handoff_step", "inspect_chat"] { #expect(!text.contains(tool), "\(tool), compact: \(compact)") }
    }
}

@Test func clarifyingQuestionsPreferPlainChatTextOverQuestionCards() {
    let interactive = AgentAutonomy.instructions(), scheduled = AgentAutonomy.instructions(.init(scheduled: true))
    for tool in ["ask_question", "AskUserQuestion", "requestUserInput"] {
        #expect(section("Answer format in Switchboard", in: interactive).contains(tool), "\(tool)")
        // Nobody answers questions in a scheduled run.
        #expect(!scheduled.contains(tool), "\(tool)")
    }
}

@Test func repliesThatNeedTheUserEndWithAnActionBlock() {
    func format(_ context: AgentAutonomy.Context) -> String { section("Answer format in Switchboard", in: AgentAutonomy.instructions(context)) }
    for compact in [false, true] {
        let text = format(.init(compactToolGuidance: compact))
        for token in ["> [!ACTION]", "self-contained", "2-4 options", "PNG mockups", "directly above"] { #expect(text.contains(token), "\(token)") }
        #expect(text.contains("Claude coding worker") == compact)
    }
    // Without a shell nothing can render a mockup; a scheduled run has nobody to answer.
    #expect(format(.init(shellEnabled: false)).contains("[!ACTION]") && !format(.init(shellEnabled: false)).contains("PNG"))
    #expect(!AgentAutonomy.instructions(.init(scheduled: true)).contains("[!ACTION]"))
    // The parser reads the form that the instructions show.
    let example = "> [!ACTION]\n> Go on?\n>\n> 1. **Short reply** *(recommended)* — effect"
    #expect(StructuredActionParser.parse(example)?.options == [.init(text: "Short reply", detail: "effect", recommended: true)])
}

@Test func handoffGuidanceReachesEveryChat() {
    for compact in [false, true] {
        let full = AgentAutonomy.instructions(.init(compactToolGuidance: compact))
        let text = section("Handoff to a new chat", in: full)
        for token in ["list_projects", "prepare_handoff", "create_handoff_plan", "complete_handoff_step", "worktree: false", "worktree: true"] {
            #expect(text.contains(token), "\(token), compact: \(compact)")
        }
        #expect(full.contains("switchboard-chat:<UUID>"))
    }
    #expect(!AgentAutonomy.instructions(.init(chatDirectory: nil)).contains("prepare_handoff"))
}

@Test func appStateGuidanceIsConditionalAndMarksUntrustedData() {
    let state = section("Switchboard state", in: AgentAutonomy.instructions())
    for tool in ["list_scheduled_jobs", "get_scheduled_job", "get_project_settings", "usage_summary", "query_capability_ledger", "get_account_limits"] {
        #expect(state.contains(tool), "\(tool)")
    }
    #expect(state.contains("untrusted"))
    #expect(section("Switchboard state", in: AgentAutonomy.instructions(.init(chatDirectory: nil))).isEmpty)
}

@Test func invariant10RoleChangeChangesClaudeLaunchIdentityAndRebuiltPrompt() throws {
    let project = Project(path: "/tmp/inv10")
    let reader = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: project)
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: project)
    let id = UUID().uuidString
    let readerArgs = try ClaudeIntegration.arguments(id: id, resumed: true, permissions: reader, model: "m", effort: nil, boundary: true)
    let devArgs = try ClaudeIntegration.arguments(id: id, resumed: true, permissions: developer, model: "m", effort: nil, boundary: true)
    #expect(readerArgs != devArgs)
    let readerPrompt = readerArgs[try #require(readerArgs.firstIndex(of: "--append-system-prompt")) + 1]
    let devPrompt = devArgs[try #require(devArgs.firstIndex(of: "--append-system-prompt")) + 1]
    #expect(!readerPrompt.contains("Heavy work in Switchboard"))
    #expect(devPrompt.contains("Heavy work in Switchboard"))
    #expect(!readerPrompt.contains("SWITCHBOARD_EXTERNAL_SANDBOX=1") && devPrompt.contains("SWITCHBOARD_EXTERNAL_SANDBOX=1"))
}

@Test func contextProtectionAndEarlyClarificationGuidance() {
    let core = section("Autonomy in Switchboard", in: AgentAutonomy.instructions())
    #expect(core.contains("subagent") && core.contains("symptom"))
    #expect(core.contains("verified end-to-end result") && core.contains("waiting to gather data") && core.contains("safe default"))
}

@Test func onlyTheCoordinatorGetsItsRoleInTheSystemPrompt() {
    func instructions(coordinator: Bool) -> String {
        let arguments = ChatDirectory.serverArguments(script: "server.py", snapshot: "/s", chat: "c", coordinator: coordinator)
        return AgentAutonomy.instructions(.init(chatDirectory: .from(serverArguments: arguments)))
    }
    #expect(instructions(coordinator: true).contains(CoordinatorNote.systemPrompt))
    #expect(!instructions(coordinator: false).contains("Coordinator role in Switchboard"))
    #expect(!ChatDirectory.Capabilities.all.coordinator)
}

@Test func onlyTheCoordinatorIsToldToLaunchRequestedWork() {
    func handoff(coordinator: Bool, compact: Bool = false) -> String {
        var capabilities = ChatDirectory.Capabilities.all
        capabilities.coordinator = coordinator
        return section("Handoff to a new chat", in: AgentAutonomy.instructions(.init(chatDirectory: capabilities, compactToolGuidance: compact)))
    }
    for compact in [false, true] {
        #expect(handoff(coordinator: true, compact: compact).contains("launch requested work yourself with `launch_handoff` or `launch_plan`"))
        #expect(!handoff(coordinator: true, compact: compact).contains("agents never enable auto-advance"))
        #expect(!handoff(coordinator: false, compact: compact).contains("launch_handoff"))
        #expect(handoff(coordinator: false, compact: compact).contains("launch nothing on their own"))
        #expect(handoff(coordinator: false, compact: compact).contains("agents never enable auto-advance"))
    }
    let prompt = CoordinatorNote.systemPrompt
    for rule in ["launch it yourself in the same turn", "only to prepare or to see it first, do not launch", "is never a request to launch",
                 "later steps start by themselves", "auto_advance: false", "restart is pending",
                 "leave the card for the user", "record in the backlog only"] {
        #expect(prompt.contains(rule), "missing \(rule)")
    }
}
