import Foundation
import Testing
import ContextCore
@testable import ClaudeAdapter

/// Guidance in both languages. Tests check structure and literal identifiers; the wording is free to change.
private func bothLanguages(_ context: AgentAutonomy.Context = .full) -> (ru: String, en: String) {
    let ru = AgentAutonomy.instructions(context, language: .russian)
    let en = AgentAutonomy.instructions(context, language: .english)
    #expect(!ru.isEmpty && !en.isEmpty && ru != en)
    return (ru, en)
}

/// The section that starts with `heading`; empty when the context omits it.
private func section(_ heading: String, in text: String) -> String {
    text.components(separatedBy: "\n\n").first { $0.hasPrefix(heading) } ?? ""
}

@Test func autonomyGuidanceIsLocalizedAndSeparateFromPermissionFlags() throws {
    let (ru, en) = bothLanguages()
    #expect(ru.hasPrefix("Автономность в Switchboard") && en.hasPrefix("Autonomy in Switchboard"))
    let arguments = try ClaudeIntegration.arguments(id: "s", resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile, model: "model", effort: nil, scheduled: true)
    #expect(!arguments.contains("bypassPermissions"))
    #expect(arguments.filter { $0 == "--append-system-prompt" }.count == 1)
    let promptIndex = try #require(arguments.firstIndex(of: "--append-system-prompt"))
    let expected = AgentAutonomy.instructions(.init(
        shellEnabled: true, externalBoundary: false, scheduled: true,
        browserAttached: false, userChromeAttached: false, chatDirectory: nil, compactToolGuidance: false
    ))
    #expect(arguments[promptIndex + 1].contains(expected))
}

@Test func heavyWorkRuleIsSharedInBothLanguagesAndGatedOnShell() {
    let ru = AgentAutonomy.instructions(language: .russian)
    let en = AgentAutonomy.instructions(language: .english)
    #expect(ru.contains("Тяжёлая работа в Switchboard") && ru.contains("vm.loadavg"))
    #expect(en.contains("Heavy work in Switchboard") && en.contains("vm.loadavg"))
    #expect(ru.contains("\"complete\": false") && en.contains("\"complete\": false"))
    #expect(!ru.contains("dangerouslyDisableSandbox") && !en.contains("dangerouslyDisableSandbox"))
    #expect(!ru.contains("8 декабря 2026") && !en.contains("December 8, 2026"))

    let noShell = AgentAutonomy.Context(shellEnabled: false, externalBoundary: true, scheduled: false, browserAttached: false, userChromeAttached: false, chatDirectory: nil)
    #expect(!AgentAutonomy.instructions(noShell, language: .english).contains("Heavy work in Switchboard"))
    #expect(!AgentAutonomy.instructions(noShell, language: .russian).contains("Тяжёлая работа в Switchboard"))
}

@Test func refusalRuleReachesEveryChatInBothLanguages() {
    // Even the smallest chat gets the rule.
    for context in [AgentAutonomy.Context.full, .init(shellEnabled: false, externalBoundary: false, scheduled: true, browserAttached: false, chatDirectory: nil)] {
        let (ru, en) = bothLanguages(context)
        for text in [section("После отказа в Switchboard", in: ru), section("After a refusal in Switchboard", in: en)] {
            for token in ["Operation not permitted", "$SWITCHBOARD_SETTINGS_PROPOSALS", "project_diagnostics", "inspect_chat", "app_log", "request_app_restart"] {
                #expect(text.contains(token), "\(token)")
            }
        }
    }
    // Same place in both languages: after autonomy, before browsers.
    let (ru, en) = bothLanguages()
    for (text, sections) in [(ru, ["Автономность", "После отказа", "Браузеры"]), (en, ["Autonomy", "After a refusal", "Browsers"])] {
        let positions = sections.compactMap { text.range(of: $0)?.lowerBound }
        #expect(positions.count == 3 && positions == positions.sorted())
    }
}

@Test func refusalGuidanceLimitsSwiftPMCorrectionToConfirmedOuterBoundaryAndShell() {
    let (ru, en) = bothLanguages()
    for text in [ru, en] {
        for token in ["SWITCHBOARD_EXTERNAL_SANDBOX=1", "swift build --disable-sandbox", "swift test --disable-sandbox",
                      "sandbox-exec: sandbox_apply: Operation not permitted", "nono", "PostgreSQL", "shmget", "rm -rf"] {
            #expect(text.contains(token), "\(token)")
        }
    }

    // Omitted when shell is off or outside the external boundary.
    for context in [AgentAutonomy.Context(shellEnabled: false, externalBoundary: true),
                    AgentAutonomy.Context(shellEnabled: true, externalBoundary: false)] {
        let (ru, en) = bothLanguages(context)
        for text in [ru, en] {
            #expect(!text.contains("SWITCHBOARD_EXTERNAL_SANDBOX=1") && !text.contains("--disable-sandbox") && !text.contains("shmget"))
        }
    }
}

@Test func modularCoreStaysCompactAndGatesAddendaByCapability() {
    let bareInteractive = AgentAutonomy.Context(
        shellEnabled: false, externalBoundary: false, scheduled: false,
        browserAttached: false, userChromeAttached: false, chatDirectory: nil
    )
    let coreEN = AgentAutonomy.instructions(bareInteractive, language: .english)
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
    let schedEN = AgentAutonomy.instructions(scheduledCtx, language: .english)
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
    let compactEN = AgentAutonomy.instructions(compactDev, language: .english)
    let fullEN = AgentAutonomy.instructions(fullDev, language: .english)
    #expect(compactEN.utf8.count < fullEN.utf8.count)
    #expect(compactEN.contains("untrusted"))
    #expect(!compactEN.contains("list_scheduled_jobs"))
    #expect(fullEN.contains("list_scheduled_jobs"))

    // Reader backlog omits write clause; Editor/Developer backlog includes it.
    let readOnlyBacklog = AgentAutonomy.instructions(.init(chatDirectory: .init(backlogRead: true, backlogWrite: false)), language: .english)
    #expect(readOnlyBacklog.contains("list_backlog") && !readOnlyBacklog.contains("add_backlog_item"))
    let rwBacklog = AgentAutonomy.instructions(.init(chatDirectory: .init(backlogRead: true, backlogWrite: true)), language: .english)
    #expect(rwBacklog.contains("list_backlog") && rwBacklog.contains("add_backlog_item"))

    // SettingsProposalInbox omits shell-only rules when shell is off, keeping folderBoundaryRule.
    for lang in [AppLanguage.english, .russian] {
        let noShellProposals = SettingsProposalInbox.instructions(shellEnabled: false, language: lang)
        #expect(noShellProposals.contains(SettingsProposalInbox.folderBoundaryRule(language: lang)))
        #expect(!noShellProposals.contains(SettingsProposalInbox.boundaryCommandRule(language: lang)))
        #expect(!noShellProposals.contains(SettingsProposalInbox.keychainItemRule(language: lang)))
        #expect(!noShellProposals.contains(SettingsProposalInbox.gitBoundaryRule(language: lang)))
    }
}

@Test func chatReferenceRuleNamesTheInspectTool() {
    let ru = AgentAutonomy.instructions(language: .russian)
    let en = AgentAutonomy.instructions(language: .english)
    #expect(ru.contains("switchboard-chat:<UUID>") && ru.contains("inspect_chat"))
    #expect(en.contains("switchboard-chat:<UUID>") && en.contains("inspect_chat"))
}

@Test func verificationQueueGuidancePreservesTaskOwnershipAndPublicationGates() {
    let (ru, en) = bothLanguages()
    let ruHeavy = section("Тяжёлая работа в Switchboard", in: ru), enHeavy = section("Heavy work in Switchboard", in: en)
    #expect(ruHeavy.contains("очеред") && ruHeavy.contains("публикаци"))
    #expect(enHeavy.contains("queue") && enHeavy.contains("publication"))
}

@Test func clarifyingQuestionsPreferPlainChatTextOverQuestionCards() {
    let interactive = bothLanguages(), scheduled = bothLanguages(.init(scheduled: true))
    for tool in ["ask_question", "AskUserQuestion", "requestUserInput"] {
        #expect(section("Формат ответа в Switchboard", in: interactive.ru).contains(tool), "\(tool)")
        #expect(section("Answer format in Switchboard", in: interactive.en).contains(tool), "\(tool)")
        // Nobody answers questions in a scheduled run.
        #expect(!scheduled.ru.contains(tool) && !scheduled.en.contains(tool), "\(tool)")
    }
}

@Test func handoffGuidanceReachesEveryChatInBothLanguages() {
    for compact in [false, true] {
        let (ru, en) = bothLanguages(.init(compactToolGuidance: compact))
        for text in [section("Хендофф в новый чат", in: ru), section("Handoff to a new chat", in: en)] {
            for token in ["list_projects", "prepare_handoff", "create_handoff_plan", "complete_handoff_step", "worktree: false", "worktree: true"] {
                #expect(text.contains(token), "\(token), compact: \(compact)")
            }
        }
        #expect(ru.contains("switchboard-chat:<UUID>") && en.contains("switchboard-chat:<UUID>"))
    }
    let (ru, en) = bothLanguages(.init(chatDirectory: nil))
    #expect(!ru.contains("prepare_handoff") && !en.contains("prepare_handoff"))
}

@Test func appStateGuidanceIsConditionalAndMarksUntrustedDataInBothLanguages() {
    let (ru, en) = bothLanguages()
    let ruState = section("Состояние Switchboard", in: ru), enState = section("Switchboard state", in: en)
    for tool in ["list_scheduled_jobs", "get_scheduled_job", "get_project_settings", "usage_summary", "query_capability_ledger"] {
        #expect(ruState.contains(tool) && enState.contains(tool), "\(tool)")
    }
    #expect(ruState.contains("недоверенн") && enState.contains("untrusted"))
    let without = bothLanguages(.init(chatDirectory: nil))
    #expect(section("Состояние Switchboard", in: without.ru).isEmpty && section("Switchboard state", in: without.en).isEmpty)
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
    #expect(!readerPrompt.contains("Heavy work in Switchboard") && !readerPrompt.contains("Тяжёлая работа в Switchboard"))
    #expect(devPrompt.contains("Heavy work in Switchboard") || devPrompt.contains("Тяжёлая работа в Switchboard"))
    #expect(!readerPrompt.contains("SWITCHBOARD_EXTERNAL_SANDBOX=1") && devPrompt.contains("SWITCHBOARD_EXTERNAL_SANDBOX=1"))
}

@Test func contextProtectionAndEarlyClarificationGuidanceReachesBothLanguages() {
    let (ru, en) = bothLanguages()
    let ruCore = section("Автономность в Switchboard", in: ru), enCore = section("Autonomy in Switchboard", in: en)
    #expect(ruCore.contains("подагент") && ruCore.contains("симптом"))
    #expect(enCore.contains("subagent") && enCore.contains("symptom"))
}
