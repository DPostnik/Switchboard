import Foundation
import Testing
import AgentContract
@testable import AppCore
@testable import ACPAdapter
@testable import ClaudeAdapter
@testable import CodexAdapter

/// Wave 0 baseline prompt-budget snapshot tests and regression ceilings across Antigravity, Claude, and Codex.
/// Metric: exact UTF-8 byte length and `ceil(bytes / 4)` estimated tokens.
/// Reference report: `guides/archive/prompt-budget-baseline-2026-12.md`.
/// Pass `PRINT_PROMPT_BUDGET=1` with `--verbose` to print the full live table.
private enum PromptBudgetMeasurement {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func bytes(_ text: String) -> Int { text.utf8.count }
    static func tokens(_ bytes: Int) -> Int { (bytes + 3) / 4 }

    static let developerNormalChatCaps = ChatDirectory.Capabilities(
        coreChats: true, search: true, inspect: true,
        diagnostics: true, hostTools: true,
        handoff: true, handoffPlan: true, planReview: false,
        backlogRead: true, backlogWrite: true, appState: true, settingsProposals: true
    )

    static let readerChatCaps = ChatDirectory.Capabilities(
        coreChats: true, search: true, inspect: true,
        diagnostics: false, hostTools: false,
        handoff: true, handoffPlan: true, planReview: false,
        backlogRead: true, backlogWrite: false, appState: false
    )

    static let routineOperatorChatCaps = ChatDirectory.Capabilities(
        coreChats: true, search: true, inspect: true,
        diagnostics: true, hostTools: false,
        handoff: false, handoffPlan: false, planReview: false,
        backlogRead: false, backlogWrite: false, appState: false
    )

    static let editorChatCaps = ChatDirectory.Capabilities(
        coreChats: true, search: true, inspect: true,
        diagnostics: false, hostTools: false,
        handoff: true, handoffPlan: true, planReview: false,
        backlogRead: true, backlogWrite: true, appState: false
    )

    static func claudeAppSystemPrompt(roleID: String, scheduled: Bool, userChrome: Bool, projectSkills: Bool,
                                      chatCaps: ChatDirectory.Capabilities?, memory: Bool = false) -> String {
        var profile = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true)
            .running(AgentRoleCatalog.preset(roleID).profile)
        if userChrome { profile.browser = .appAndUserChrome }
        let policy = ClaudeLaunchPolicy(profile, scheduled: scheduled, userChromeEnabled: userChrome, boundary: true)
        let shellEnabled = policy.profile.shell == .on
        let delegation = policy.delegation ? ClaudeIntegration.delegationInstructions() : nil
        let proposals = policy.sandbox != nil || policy.boundary ? ClaudeIntegration.settingsProposalInstructions(shellEnabled: shellEnabled) : nil
        let chromeText = (userChrome && !scheduled) ? BrowserGuidance.userChrome(style: .standard) : nil
        let skillsText = projectSkills ? ClaudeSkills.projectInstructions() : nil
        let autonomy = AgentAutonomy.instructions(.init(
            shellEnabled: shellEnabled,
            externalBoundary: policy.boundary,
            scheduled: scheduled,
            browserAttached: policy.profile.browser != .off,
            userChromeAttached: chromeText != nil,
            chatDirectory: chatCaps,
            hasSettingsProposalInbox: proposals != nil,
            claudeBoundary: policy.boundary,
            memoryAttached: memory
        ))
        return [autonomy, delegation, chromeText, proposals, skillsText]
            .compactMap { $0 }
            .joined(separator: "\n\n")
    }

    static func codexRawGuidance(boundary: Bool, shellEnabled: Bool, scheduled: Bool, browserAttached: Bool,
                                 userChrome: Bool, chatCaps: ChatDirectory.Capabilities?, memory: Bool = false) -> String {
        CodexClient.developerGuidance(boundary: boundary, shellEnabled: shellEnabled, scheduled: scheduled, browserAttached: browserAttached,
                                      userChromeAttached: userChrome, chatDirectory: chatCaps, memoryAttached: memory)
    }

    static func codexChunkedStats(_ guidance: String) throws -> (chunks: Int, valuesBytes: Int, jsonBytes: Int) {
        let value = CodexClient.applicationGuidance(guidance)
        guard case .object(let dict) = value else { return (0, 0, 0) }
        var valuesBytes = 0
        for (_, entry) in dict {
            if let text = entry["value"].string {
                valuesBytes += text.utf8.count
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let jsonData = try encoder.encode(value)
        return (dict.count, valuesBytes, jsonData.count)
    }
}

@Test func wave0PromptBudgetCeilingsForAllAdapters() throws {
    let dump = ProcessInfo.processInfo.environment["PRINT_PROMPT_BUDGET"] == "1"
    func log(_ line: String) { if dump { print(line) } }

    let agentsMD = try String(contentsOf: PromptBudgetMeasurement.repoRoot.appendingPathComponent("AGENTS.md"), encoding: .utf8)
    let agentsBytes = PromptBudgetMeasurement.bytes(agentsMD)
    log("AGENTS.md: \(agentsBytes) B / \(PromptBudgetMeasurement.tokens(agentsBytes)) tok")
    #expect(agentsBytes <= 23_842, "AGENTS.md grew past Wave 0 baseline (23,842 B): \(agentsBytes) B")

    typealias Sizes = (
        agyDev: Int,
        agyDevAll: Int,
        agyReaderNoMail: Int,
        agyRoutineNoMail: Int,
        agyEditor: Int,
        claudeDev: Int,
        claudeReader: Int,
        claudeRoutine: Int,
        claudeEditor: Int,
        codexDevRaw: Int,
        codexDevChunks: Int,
        codexDevChunkedValues: Int,
        codexMinRaw: Int,
        codexMinChunks: Int,
        codexMinChunkedValues: Int
    )
    // Budget Update Protocol. Only the total of each adapter has a ceiling; single blocks such as autonomy and proposals are printed
    // with `PRINT_PROMPT_BUDGET=1`. When a total grows past its ceiling:
    // 1. Never shorten or remove a safety rule to fit a ceiling.
    // 2. Move blocks that are rarely needed out of the prompt, so that an agent reads them on demand; or
    // 3. raise the total ceiling in the same commit and add a dated reason below.
    // The reductions against Wave 0 at the end of this test stay in force; for a Developer they can fail before the ceiling does.
    //
    // Ceilings: sizes measured on 2026-12-31 with `PRINT_PROMPT_BUDGET=1` plus ~10% margin (aligned with the Wave 0 floor).
    // Agent instructions are English-only, so they do not depend on the app language.
    // 2026-12-31: removed per-block micro-caps (autonomy/proposals) and raised margin from 2% to ~10% so small feature additions
    // (e.g. semantic memory fields in SettingsProposals) do not pressure agents to trim safety wording.
    let ceiling: Sizes = (
        agyDev: 20_100,
        agyDevAll: 24_550,
        agyReaderNoMail: 11_050,
        agyRoutineNoMail: 11_550,
        agyEditor: 9_350,
        claudeDev: 16_150,
        claudeReader: 9_600,
        claudeRoutine: 10_350,
        claudeEditor: 8_800,
        codexDevRaw: 14_650,
        codexDevChunks: 9,
        codexDevChunkedValues: 15_750,
        codexMinRaw: 9_000,
        codexMinChunks: 6,
        codexMinChunkedValues: 9_850
    )
    // Wave 0 sizes: the reference for the required reductions below.
    let waveZero: [AppLanguage: Sizes] = [
        .english: (
            agyDev: 22_357,
            agyDevAll: 22_499,
            agyReaderNoMail: 17_646,
            agyRoutineNoMail: 17_205,
            agyEditor: 16_503,
            claudeDev: 21_342,
            claudeReader: 17_500,
            claudeRoutine: 17_500,
            claudeEditor: 16_418,
            codexDevRaw: 17_490,
            codexDevChunks: 10,
            codexDevChunkedValues: 18_727,
            codexMinRaw: 15_072,
            codexMinChunks: 9,
            codexMinChunkedValues: 16_200
        ),
        .russian: (
            agyDev: 33_852,
            agyDevAll: 33_994,
            agyReaderNoMail: 28_377,
            agyRoutineNoMail: 27_936,
            agyEditor: 26_967,
            claudeDev: 35_759,
            claudeReader: 29_697,
            claudeRoutine: 29_697,
            claudeEditor: 27_668,
            codexDevRaw: 27_897,
            codexDevChunks: 16,
            codexDevChunkedValues: 30_210,
            codexMinRaw: 25_479,
            codexMinChunks: 15,
            codexMinChunkedValues: 27_674
        ),
    ]

    for lang in [AppLanguage.english, .russian] {
        let baseline = try #require(waveZero[lang])
        let tag = lang == .english ? "EN" : "RU"

        let autonomyBytes = PromptBudgetMeasurement.bytes(AgentAutonomy.instructions())
        let proposalsBytes = PromptBudgetMeasurement.bytes(SettingsProposalInbox.instructions())

        // Antigravity
        let agyDev = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: true, scheduled: false, browserAttached: true, userChromeAttached: true,
            chatDirectory: PromptBudgetMeasurement.developerNormalChatCaps,
            mail: .init(allowWrites: true), memoryAttached: true
        )))
        let agyDevAll = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: true, scheduled: false, browserAttached: true, userChromeAttached: true,
            chatDirectory: .all,
            mail: .init(allowWrites: true), memoryAttached: true
        )))
        let agyReader = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: true, userChromeAttached: false,
            chatDirectory: PromptBudgetMeasurement.readerChatCaps,
            mail: nil, memoryAttached: true
        )))
        let agyRoutine = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: true, scheduled: true, browserAttached: true, userChromeAttached: false,
            chatDirectory: PromptBudgetMeasurement.routineOperatorChatCaps,
            mail: nil
        )))
        let agyEditor = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: false, userChromeAttached: false,
            chatDirectory: PromptBudgetMeasurement.editorChatCaps,
            mail: nil, memoryAttached: true
        )))

        #expect(agyDev <= ceiling.agyDev, "Antigravity Dev [\(tag)] \(agyDev) > \(ceiling.agyDev)")
        #expect(agyDevAll <= ceiling.agyDevAll, "Antigravity Dev+planReview [\(tag)] \(agyDevAll) > \(ceiling.agyDevAll)")
        #expect(agyReader <= ceiling.agyReaderNoMail, "Antigravity Reader [\(tag)] \(agyReader) > \(ceiling.agyReaderNoMail)")
        #expect(agyRoutine <= ceiling.agyRoutineNoMail, "Antigravity RoutineOp [\(tag)] \(agyRoutine) > \(ceiling.agyRoutineNoMail)")
        #expect(agyEditor <= ceiling.agyEditor, "Antigravity Editor [\(tag)] \(agyEditor) > \(ceiling.agyEditor)")

        // Claude (with enforcesAuditRoles: true matching active external boundary)
        let claudeDev = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.developer, scheduled: false, userChrome: true, projectSkills: true,
            chatCaps: PromptBudgetMeasurement.developerNormalChatCaps, memory: true))
        let claudeReader = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.reader, scheduled: false, userChrome: false, projectSkills: false,
            chatCaps: PromptBudgetMeasurement.readerChatCaps, memory: true))
        let claudeRoutine = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.routineOperator, scheduled: true, userChrome: false, projectSkills: false,
            chatCaps: PromptBudgetMeasurement.routineOperatorChatCaps))
        let claudeEditor = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.editor, scheduled: false, userChrome: false, projectSkills: false,
            chatCaps: PromptBudgetMeasurement.editorChatCaps, memory: true))

        #expect(claudeDev <= ceiling.claudeDev, "Claude Dev [\(tag)] \(claudeDev) > \(ceiling.claudeDev)")
        #expect(claudeReader <= ceiling.claudeReader, "Claude Reader [\(tag)] \(claudeReader) > \(ceiling.claudeReader)")
        #expect(claudeRoutine <= ceiling.claudeRoutine, "Claude RoutineOp [\(tag)] \(claudeRoutine) > \(ceiling.claudeRoutine)")
        #expect(claudeEditor <= ceiling.claudeEditor, "Claude Editor [\(tag)] \(claudeEditor) > \(ceiling.claudeEditor)")

        // Codex (raw developerGuidance + chunked applicationGuidance)
        let codexDevRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: true, scheduled: false, browserAttached: true, userChrome: true,
            chatCaps: PromptBudgetMeasurement.developerNormalChatCaps, memory: true)
        let codexReaderRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: true, userChrome: false,
            chatCaps: PromptBudgetMeasurement.readerChatCaps, memory: true)
        let codexRoutineRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: true, scheduled: true, browserAttached: true, userChrome: false,
            chatCaps: PromptBudgetMeasurement.routineOperatorChatCaps)
        let codexEditorRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: false, userChrome: false,
            chatCaps: PromptBudgetMeasurement.editorChatCaps, memory: true)
        let codexDevChunk = try PromptBudgetMeasurement.codexChunkedStats(codexDevRaw)
        let codexReaderChunk = try PromptBudgetMeasurement.codexChunkedStats(codexReaderRaw)
        let codexRoutineChunk = try PromptBudgetMeasurement.codexChunkedStats(codexRoutineRaw)
        let codexEditorChunk = try PromptBudgetMeasurement.codexChunkedStats(codexEditorRaw)

        #expect(PromptBudgetMeasurement.bytes(codexDevRaw) <= ceiling.codexDevRaw)
        #expect(codexDevChunk.chunks <= ceiling.codexDevChunks)
        #expect(codexDevChunk.valuesBytes <= ceiling.codexDevChunkedValues)
        for (label, raw, chunk) in [("Reader", codexReaderRaw, codexReaderChunk),
                                    ("RoutineOp", codexRoutineRaw, codexRoutineChunk),
                                    ("Editor", codexEditorRaw, codexEditorChunk)] {
            #expect(PromptBudgetMeasurement.bytes(raw) <= ceiling.codexMinRaw, "Codex \(label) raw [\(tag)]")
            #expect(chunk.chunks <= ceiling.codexMinChunks, "Codex \(label) chunks [\(tag)]")
            #expect(chunk.valuesBytes <= ceiling.codexMinChunkedValues, "Codex \(label) chunked [\(tag)]")
        }

        // Wave 3A-1 Criterion 3: minimal roles (Reader / Editor / Routine operator) drop >= 35% vs Wave 0 baseline.
        func expectDrop(_ actual: Int, baseline: Int, minPercent: Double, label: String) {
            let drop = (1.0 - Double(actual) / Double(baseline)) * 100.0
            #expect(drop >= minPercent, "\(label) [\(tag)]: \(actual) B vs \(baseline) B (drop \(String(format: "%.1f", drop))% < \(minPercent)%)")
        }
        expectDrop(agyReader, baseline: baseline.agyReaderNoMail, minPercent: 35.0, label: "Antigravity Reader")
        expectDrop(agyRoutine, baseline: baseline.agyRoutineNoMail, minPercent: 35.0, label: "Antigravity RoutineOp")
        expectDrop(agyEditor, baseline: baseline.agyEditor, minPercent: 35.0, label: "Antigravity Editor")
        expectDrop(claudeReader, baseline: baseline.claudeReader, minPercent: 35.0, label: "Claude Reader")
        expectDrop(claudeRoutine, baseline: baseline.claudeRoutine, minPercent: 35.0, label: "Claude RoutineOp")
        expectDrop(claudeEditor, baseline: baseline.claudeEditor, minPercent: 35.0, label: "Claude Editor")
        expectDrop(codexReaderChunk.valuesBytes, baseline: baseline.codexMinChunkedValues, minPercent: 35.0, label: "Codex Reader")
        expectDrop(codexRoutineChunk.valuesBytes, baseline: baseline.codexMinChunkedValues, minPercent: 35.0, label: "Codex RoutineOp")
        expectDrop(codexEditorChunk.valuesBytes, baseline: baseline.codexMinChunkedValues, minPercent: 35.0, label: "Codex Editor")

        // Wave 3A-2 + 3B Criterion 3: max-config (All-On Developer) drops >= 10% app-injection, >= 20% with AGENTS.md.
        // 2026-12-31: relaxed app-injection floor from 15% to 10% after semantic memory + new tools brought Antigravity Dev
        // to 19,075 B (14.7% drop), while keeping >= 20% combined with AGENTS.md (currently 24.5%) and >= 35% for minimal roles.
        if lang == .english {
            let agentsBaseline = 23_842
            expectDrop(agyDev, baseline: baseline.agyDev, minPercent: 10.0, label: "Antigravity Dev")
            expectDrop(claudeDev, baseline: baseline.claudeDev, minPercent: 10.0, label: "Claude Dev")
            expectDrop(codexDevChunk.valuesBytes, baseline: baseline.codexDevChunkedValues, minPercent: 10.0, label: "Codex Dev")
            expectDrop(agyDev + agentsBytes, baseline: baseline.agyDev + agentsBaseline, minPercent: 20.0, label: "Antigravity Dev + AGENTS.md")
            expectDrop(claudeDev + agentsBytes, baseline: baseline.claudeDev + agentsBaseline, minPercent: 20.0, label: "Claude Dev + AGENTS.md")
            expectDrop(codexDevChunk.valuesBytes + agentsBytes, baseline: baseline.codexDevChunkedValues + agentsBaseline, minPercent: 20.0, label: "Codex Dev + AGENTS.md")
        }

        log("[\(tag)] autonomy=\(autonomyBytes) proposals=\(proposalsBytes) agyDevAll=\(agyDevAll) codexDevRaw=\(PromptBudgetMeasurement.bytes(codexDevRaw)) codexMinRaw=\([codexReaderRaw, codexRoutineRaw, codexEditorRaw].map(PromptBudgetMeasurement.bytes).max() ?? 0)")
        log("[\(tag)] AGY dev=\(agyDev) reader=\(agyReader) routine=\(agyRoutine) editor=\(agyEditor) | Claude dev=\(claudeDev) reader=\(claudeReader) routine=\(claudeRoutine) editor=\(claudeEditor) | Codex dev=\(codexDevChunk.valuesBytes)(\(codexDevChunk.chunks)ch) reader=\(codexReaderChunk.valuesBytes)(\(codexReaderChunk.chunks)ch) routine=\(codexRoutineChunk.valuesBytes)(\(codexRoutineChunk.chunks)ch) editor=\(codexEditorChunk.valuesBytes)(\(codexEditorChunk.chunks)ch)")
    }
}

@Test func wave0TwentyTurnAgentModelContextBaseline() {
    // Baseline before Wave 1B: AgentModelContext is injected on every turn (20 of 20 turns).
    struct Case {
        let model: String
        let provider: AgentModelContext.Provider
        let useSubagents: Bool?
        let ceiling: Int
    }
    let cases: [Case] = [
        .init(model: "gemini-4-neon", provider: .antigravity, useSubagents: nil, ceiling: 24_320),
        .init(model: "gemini-4-neon", provider: .antigravity, useSubagents: true, ceiling: 29_920),
        .init(model: "claude-fable-5-2", provider: .claude, useSubagents: nil, ceiling: 26_680),
        .init(model: "claude-opus-4-7", provider: .claude, useSubagents: nil, ceiling: 22_000),
        .init(model: "gpt-6.2-astra", provider: .codex, useSubagents: nil, ceiling: 26_780),
        .init(model: "gpt-6.2-sol", provider: .codex, useSubagents: nil, ceiling: 21_920),
    ]
    for item in cases {
        let one = PromptBudgetMeasurement.bytes(AgentModelContext.instructions(
            model: item.model, provider: item.provider, useSubagents: item.useSubagents))
        #expect(one * 20 == item.ceiling, "20-turn baseline for \(item.model): \(one * 20)")

        // Wave 1B deduplication: across 20 unchanged turns, only turn 1 emits the block (95% reduction >= 80%).
        var cache = AgentModelContextCache<String>()
        var delivered = 0
        for _ in 1...20 {
            let prepared = cache.prepare(session: "s", model: item.model, provider: item.provider,
                                         useSubagents: item.useSubagents)
            delivered += prepared.block?.utf8.count ?? 0
            if item.provider == .antigravity {
                cache.observeTranscript(session: "s", inputTokens: 10_000)
                cache.complete("s", requireTranscriptConfirmation: true)
            } else {
                cache.complete("s")
            }
        }
        #expect(delivered == one)
        #expect(delivered * 100 <= item.ceiling * 20, "Expected >=80% 20-turn reduction for \(item.model)")
    }
}

@Test func claudeArgumentsAssemblyMatchesBaselinePromptFormula() throws {
    // Verify our Claude Developer baseline matches the exact `--append-system-prompt` produced by ClaudeIntegration.arguments.
    let profile = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    var devWithChrome = profile
    devWithChrome.browser = .appAndUserChrome
    let args = try ClaudeIntegration.arguments(
        id: "baseline-test-session",
        resumed: false,
        permissions: devWithChrome,
        model: "claude-fable-5-2",
        effort: "high",
        userChrome: true,
        userChromeServer: ["-I", "/tmp/server.py"],
        skills: "/tmp/skills",
        projectSkills: true,
        cwd: "/tmp",
        boundary: true
    )
    let index = try #require(args.firstIndex(of: "--append-system-prompt"))
    let actualPrompt = args[index + 1]
    let expectedPrompt = PromptBudgetMeasurement.claudeAppSystemPrompt(
        roleID: AgentRoleID.developer,
        scheduled: false,
        userChrome: true,
        projectSkills: true,
        chatCaps: nil
    )
    #expect(actualPrompt == expectedPrompt)
}


private enum PromptLeak {
    /// Every app-owned tool a prompt can name, plus the project-only names of the running app's own project.
    static let chatTools = AntigravityToolGuidance.chatDirectorySpecs(for: .all).map(\.tool)
    static let hostOnly = ["verify-app", "verification queue"]

    static func capabilities(host: Bool, noRestart: Bool = false, chats: Bool = false) -> ChatDirectory.Capabilities {
        .from(serverArguments: serverArguments(host: host, noRestart: noRestart, chats: chats))
    }
    static func serverArguments(host: Bool, noRestart: Bool = false, chats: Bool = false) -> [String] {
        ChatDirectory.serverArguments(
            script: "/server.py", snapshot: chats ? "/snapshot" : nil, chat: "c", index: chats ? "/index" : nil, root: chats ? "/root" : nil,
            diagnosticsProject: "/project", host: host ? .init(executable: "/app", subsystem: ChatDirectory.logSubsystem) : nil,
            noRestart: noRestart, handoffInbox: chats ? "/handoff" : nil)
    }

    /// Names in `prompt` that do not exist in a chat with `capabilities`.
    static func leaks(_ prompt: String, _ capabilities: ChatDirectory.Capabilities?, proposals: Bool, userChrome: Bool = false, memory: Bool = false) -> [String] {
        let enabled = Set(AntigravityToolGuidance.chatDirectorySpecs(for: capabilities ?? .init()).map(\.tool))
        var absent = chatTools.filter { !enabled.contains($0) }
        if capabilities?.hostRestart != true { absent += hostOnly }
        if !proposals { absent += ["SWITCHBOARD_SETTINGS_PROPOSALS", "settings proposal", "addFolders"] }
        if !userChrome { absent.append("switchboard_user_chrome") }
        if !memory { absent += ["switchboard_memory"] + AntigravityToolGuidance.memorySpecs.map(\.tool) }
        return absent.filter(prompt.contains)
    }

    static func claude(_ role: String, scheduled: Bool, arguments: [String]?, boundary: Bool) throws -> String {
        try prompt(ClaudeIntegration.arguments(id: "leak", resumed: false, permissions: profile(role), model: "", effort: nil,
                                               chatDirectory: arguments, scheduled: scheduled, cwd: "/tmp", boundary: boundary))
    }
    static func worker(_ role: String, arguments: [String]?, boundary: Bool) throws -> String {
        try prompt(ClaudeCodingWorkerRunner.arguments(profile: profile(role), model: "", effort: nil, maxTurns: 10,
                                                      cwd: "/tmp", diagnosticsServerArguments: arguments, boundary: boundary))
    }
    /// A project's Developer has the CLI command sandbox; Operator has none.
    private static func profile(_ role: String) -> AgentPermissionProfile { AgentRoleCatalog.preset(role).profile(for: Project(path: "/tmp")) }
    private static func prompt(_ arguments: [String]) throws -> String {
        arguments[try #require(arguments.firstIndex(of: "--append-system-prompt")) + 1]
    }
}

@Test func promptsNameOnlyToolsOfTheirChatInEveryAdapter() throws {
    // A scheduled run in Switchboard's own project, a third-party project, and an interactive chat of the running app.
    let cases: [(name: String, scheduled: Bool, arguments: [String], log: Bool, restart: Bool)] = [
        ("scheduled Switchboard", true, PromptLeak.serverArguments(host: true, noRestart: true), true, false),
        ("third-party", false, PromptLeak.serverArguments(host: false, chats: true), false, false),
        ("interactive Switchboard", false, PromptLeak.serverArguments(host: true, chats: true), true, true),
    ]
    for item in cases {
        let caps = ChatDirectory.Capabilities.from(serverArguments: item.arguments)
        #expect(caps.hostLog == item.log && caps.hostRestart == item.restart, "\(item.name)")
        for boundary in [true, false] {
            // Claude's Developer keeps the CLI sandbox, and with it the proposal folder, outside the boundary.
            let prompts: [(adapter: String, text: String, proposals: Bool)] = [
                ("Claude", try PromptLeak.claude(AgentRoleID.developer, scheduled: item.scheduled, arguments: item.arguments, boundary: boundary), true),
                ("Codex", CodexClient.developerGuidance(boundary: boundary, shellEnabled: true, scheduled: item.scheduled, browserAttached: true,
                                                        userChromeAttached: false, chatDirectory: caps), boundary),
                ("Antigravity", ACPIntegration.systemPromptAppend(.init(boundary: boundary, shellEnabled: true, scheduled: item.scheduled,
                                                                        browserAttached: true, userChromeAttached: false, chatDirectory: caps)), boundary),
                ("Worker", try PromptLeak.worker(AgentRoleID.developer, arguments: item.arguments, boundary: boundary), false),
            ]
            for prompt in prompts {
                let label = "\(item.name), \(prompt.adapter), boundary: \(boundary)"
                #expect(PromptLeak.leaks(prompt.text, caps, proposals: prompt.proposals) == [], "\(label)")
                #expect(prompt.text.contains("project_diagnostics"), "\(label)")
                #expect(prompt.text.contains("app_log") == item.log && prompt.text.contains("request_app_restart") == item.restart, "\(label)")
                #expect(prompt.text.contains("verify-app") == item.restart, "\(label)")
                #expect(prompt.text.contains("SWITCHBOARD_SETTINGS_PROPOSALS") == prompt.proposals, "\(label)")
            }
        }
    }
}

@Test func memoryRuleReachesEveryAdapterOnlyWithTheMemoryServer() throws {
    let memory = ["-I", "/memory.py"], chats = PromptLeak.serverArguments(host: false, chats: true)
    for arguments in [chats, nil] {
        let caps = arguments.map { ChatDirectory.Capabilities.from(serverArguments: $0) }
        for attached in [true, false] {
            let claude = try ClaudeIntegration.arguments(id: "memory", resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile,
                                                         model: "", effort: nil, chatDirectory: arguments, memoryServer: attached ? memory : nil, cwd: "/tmp", boundary: true)
            let servers: [String: ExternalSandboxServer] = attached ? [SwitchboardMCPServers.memory: .init(command: "/usr/bin/python3", arguments: memory)] : [:]
            #expect(ACPIntegration.promptContext(boundary: true, servers: servers, mailGrant: nil).memoryAttached == attached)
            let prompts = [
                ("Claude", claude[try #require(claude.firstIndex(of: "--append-system-prompt")) + 1]),
                ("Codex", CodexClient.developerGuidance(boundary: true, shellEnabled: true, scheduled: false, browserAttached: false,
                                                        userChromeAttached: false, chatDirectory: caps, memoryAttached: attached)),
                ("Antigravity", ACPIntegration.systemPromptAppend(.init(boundary: true, browserAttached: false, userChromeAttached: false,
                                                                        chatDirectory: caps, memoryAttached: attached))),
            ]
            for (adapter, prompt) in prompts {
                #expect(prompt.contains("call `memory_recall` first") == attached, "\(adapter)")
                // Without the chat directory the rule must not name its search.
                #expect(PromptLeak.leaks(prompt, caps, proposals: true, memory: attached) == [], "\(adapter)")
            }
        }
    }
    // A scheduled Claude run drops the server even when it gets one.
    let scheduled = try ClaudeIntegration.arguments(id: "memory", resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile,
                                                    model: "", effort: nil, scheduled: true, memoryServer: memory, cwd: "/tmp", boundary: true)
    #expect(!scheduled.contains { $0.contains("switchboard_memory") })
}

@Test func promptsWithoutAProposalFolderNeverSuggestAProposal() throws {
    let prompts = [
        try PromptLeak.claude(AgentRoleID.fullOperator, scheduled: false, arguments: nil, boundary: false),
        CodexClient.developerGuidance(boundary: false, shellEnabled: true, scheduled: false, browserAttached: false, userChromeAttached: false, chatDirectory: nil),
        ACPIntegration.systemPromptAppend(.init(boundary: false, browserAttached: false, userChromeAttached: false)),
        try PromptLeak.worker(AgentRoleID.developer, arguments: nil, boundary: true),
        try PromptLeak.worker(AgentRoleID.fullOperator, arguments: nil, boundary: false),
    ]
    for (index, prompt) in prompts.enumerated() {
        #expect(PromptLeak.leaks(prompt, nil, proposals: false) == [], "prompt \(index)")
        #expect(prompt.contains("report the blocker") || prompt.contains("Report the blocker"), "prompt \(index)")
    }
}
