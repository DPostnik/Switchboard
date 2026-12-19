import Foundation
import Testing
import AgentContract
@testable import ContextCore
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
        diagnostics: true, hostTools: true, mobileInstall: true,
        handoff: true, handoffPlan: true, planReview: false,
        backlogRead: true, backlogWrite: true, appState: true
    )

    static let readerChatCaps = ChatDirectory.Capabilities(
        coreChats: true, search: true, inspect: true,
        diagnostics: false, hostTools: false, mobileInstall: false,
        handoff: true, handoffPlan: true, planReview: false,
        backlogRead: true, backlogWrite: false, appState: false
    )

    static let routineOperatorChatCaps = ChatDirectory.Capabilities(
        coreChats: true, search: true, inspect: true,
        diagnostics: true, hostTools: false, mobileInstall: false,
        handoff: false, handoffPlan: false, planReview: false,
        backlogRead: false, backlogWrite: false, appState: false
    )

    static let editorChatCaps = ChatDirectory.Capabilities(
        coreChats: true, search: true, inspect: true,
        diagnostics: false, hostTools: false, mobileInstall: false,
        handoff: true, handoffPlan: true, planReview: false,
        backlogRead: true, backlogWrite: true, appState: false
    )

    static func claudeAppSystemPrompt(roleID: String, scheduled: Bool, userChrome: Bool, projectSkills: Bool,
                                      chatCaps: ChatDirectory.Capabilities?,
                                      language: AppLanguage) -> String {
        var profile = AgentPermissionSupport.claudeRestrictedFiles(enforcesAuditRoles: true)
            .running(AgentRoleCatalog.preset(roleID).profile)
        if userChrome { profile.browser = .appAndUserChrome }
        let policy = ClaudeLaunchPolicy(profile, scheduled: scheduled, userChromeEnabled: userChrome, boundary: true)
        let shellEnabled = policy.profile.shell == .on
        let delegation = policy.delegation ? ClaudeIntegration.delegationInstructions(language: language) : nil
        let proposals = policy.sandbox != nil || policy.boundary ? ClaudeIntegration.settingsProposalInstructions(shellEnabled: shellEnabled, language: language) : nil
        let sandboxRules = policy.boundary ? ClaudeIntegration.boundaryCommandInstructions(language: language) : nil
        let chromeText = (userChrome && !scheduled) ? BrowserGuidance.userChrome(style: .standard, language: language) : nil
        let skillsText = projectSkills ? ClaudeSkills.projectInstructions(language: language) : nil
        let autonomy = AgentAutonomy.instructions(.init(
            shellEnabled: shellEnabled,
            externalBoundary: policy.boundary,
            scheduled: scheduled,
            browserAttached: policy.profile.browser != .off,
            userChromeAttached: chromeText != nil,
            chatDirectory: chatCaps,
            compactToolGuidance: false
        ), language: language)
        return [autonomy, delegation, chromeText, sandboxRules, proposals, skillsText]
            .compactMap { $0 }
            .joined(separator: "\n\n")
    }

    static func codexRawGuidance(boundary: Bool, shellEnabled: Bool, scheduled: Bool, browserAttached: Bool,
                                 userChrome: Bool, chatCaps: ChatDirectory.Capabilities?, language: AppLanguage) -> String {
        let autonomy = AgentAutonomy.instructions(.init(
            shellEnabled: shellEnabled,
            externalBoundary: boundary,
            scheduled: scheduled,
            browserAttached: browserAttached,
            userChromeAttached: userChrome,
            chatDirectory: chatCaps,
            compactToolGuidance: false
        ), language: language)
        return autonomy
            + (userChrome ? "\n" + BrowserGuidance.userChrome(style: .standard, language: language) : "")
            + (CodexClient.settingsProposalInstructions(boundary: boundary, shellEnabled: shellEnabled, language: language).map { "\n" + $0 } ?? "")
    }

    static func codexChunkedStats(_ guidance: String, language: AppLanguage) throws -> (chunks: Int, valuesBytes: Int, jsonBytes: Int) {
        let value = CodexClient.applicationGuidance(guidance, language: language)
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

    // Exact Wave 0 baseline upper bounds (tightened in Waves 1 and 3 as reductions land).
    let expectedCeilings: [AppLanguage: (
        autonomy: Int,
        proposals: Int,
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
    )] = [
        .english: (
            autonomy: 11_661,
            proposals: 3_410,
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
            autonomy: 20_137,
            proposals: 5_341,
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
        let ceiling = try #require(expectedCeilings[lang])
        let tag = lang == .english ? "EN" : "RU"

        let autonomyBytes = PromptBudgetMeasurement.bytes(AgentAutonomy.instructions(language: lang))
        let proposalsBytes = PromptBudgetMeasurement.bytes(SettingsProposalInbox.instructions(language: lang))
        #expect(autonomyBytes <= ceiling.autonomy, "AgentAutonomy [\(tag)] \(autonomyBytes) > \(ceiling.autonomy)")
        #expect(proposalsBytes <= ceiling.proposals, "SettingsProposalInbox [\(tag)] \(proposalsBytes) > \(ceiling.proposals)")

        // Antigravity
        let agyDev = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: true, scheduled: false, browserAttached: true, userChromeAttached: true,
            chatDirectory: PromptBudgetMeasurement.developerNormalChatCaps,
            mail: .init(allowWrites: true)
        ), language: lang))
        let agyDevAll = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: true, scheduled: false, browserAttached: true, userChromeAttached: true,
            chatDirectory: .all,
            mail: .init(allowWrites: true)
        ), language: lang))
        let agyReader = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: true, userChromeAttached: false,
            chatDirectory: PromptBudgetMeasurement.readerChatCaps,
            mail: nil
        ), language: lang))
        let agyRoutine = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: true, scheduled: true, browserAttached: true, userChromeAttached: false,
            chatDirectory: PromptBudgetMeasurement.routineOperatorChatCaps,
            mail: nil
        ), language: lang))
        let agyEditor = PromptBudgetMeasurement.bytes(ACPIntegration.systemPromptAppend(.init(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: false, userChromeAttached: false,
            chatDirectory: PromptBudgetMeasurement.editorChatCaps,
            mail: nil
        ), language: lang))

        #expect(agyDev <= ceiling.agyDev, "Antigravity Dev [\(tag)] \(agyDev) > \(ceiling.agyDev)")
        #expect(agyDevAll <= ceiling.agyDevAll, "Antigravity Dev+planReview [\(tag)] \(agyDevAll) > \(ceiling.agyDevAll)")
        #expect(agyReader <= ceiling.agyReaderNoMail, "Antigravity Reader [\(tag)] \(agyReader) > \(ceiling.agyReaderNoMail)")
        #expect(agyRoutine <= ceiling.agyRoutineNoMail, "Antigravity RoutineOp [\(tag)] \(agyRoutine) > \(ceiling.agyRoutineNoMail)")
        #expect(agyEditor <= ceiling.agyEditor, "Antigravity Editor [\(tag)] \(agyEditor) > \(ceiling.agyEditor)")

        // Claude (with enforcesAuditRoles: true matching active external boundary)
        let claudeDev = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.developer, scheduled: false, userChrome: true, projectSkills: true,
            chatCaps: PromptBudgetMeasurement.developerNormalChatCaps, language: lang))
        let claudeReader = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.reader, scheduled: false, userChrome: false, projectSkills: false,
            chatCaps: PromptBudgetMeasurement.readerChatCaps, language: lang))
        let claudeRoutine = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.routineOperator, scheduled: true, userChrome: false, projectSkills: false,
            chatCaps: PromptBudgetMeasurement.routineOperatorChatCaps, language: lang))
        let claudeEditor = PromptBudgetMeasurement.bytes(PromptBudgetMeasurement.claudeAppSystemPrompt(
            roleID: AgentRoleID.editor, scheduled: false, userChrome: false, projectSkills: false,
            chatCaps: PromptBudgetMeasurement.editorChatCaps, language: lang))

        #expect(claudeDev <= ceiling.claudeDev, "Claude Dev [\(tag)] \(claudeDev) > \(ceiling.claudeDev)")
        #expect(claudeReader <= ceiling.claudeReader, "Claude Reader [\(tag)] \(claudeReader) > \(ceiling.claudeReader)")
        #expect(claudeRoutine <= ceiling.claudeRoutine, "Claude RoutineOp [\(tag)] \(claudeRoutine) > \(ceiling.claudeRoutine)")
        #expect(claudeEditor <= ceiling.claudeEditor, "Claude Editor [\(tag)] \(claudeEditor) > \(ceiling.claudeEditor)")

        // Codex (raw developerGuidance + chunked applicationGuidance)
        let codexDevRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: true, scheduled: false, browserAttached: true, userChrome: true,
            chatCaps: PromptBudgetMeasurement.developerNormalChatCaps, language: lang)
        let codexReaderRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: true, userChrome: false,
            chatCaps: PromptBudgetMeasurement.readerChatCaps, language: lang)
        let codexRoutineRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: true, scheduled: true, browserAttached: true, userChrome: false,
            chatCaps: PromptBudgetMeasurement.routineOperatorChatCaps, language: lang)
        let codexEditorRaw = PromptBudgetMeasurement.codexRawGuidance(
            boundary: true, shellEnabled: false, scheduled: false, browserAttached: false, userChrome: false,
            chatCaps: PromptBudgetMeasurement.editorChatCaps, language: lang)
        let codexDevChunk = try PromptBudgetMeasurement.codexChunkedStats(codexDevRaw, language: lang)
        let codexReaderChunk = try PromptBudgetMeasurement.codexChunkedStats(codexReaderRaw, language: lang)
        let codexRoutineChunk = try PromptBudgetMeasurement.codexChunkedStats(codexRoutineRaw, language: lang)
        let codexEditorChunk = try PromptBudgetMeasurement.codexChunkedStats(codexEditorRaw, language: lang)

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
        expectDrop(agyReader, baseline: ceiling.agyReaderNoMail, minPercent: 35.0, label: "Antigravity Reader")
        expectDrop(agyRoutine, baseline: ceiling.agyRoutineNoMail, minPercent: 35.0, label: "Antigravity RoutineOp")
        expectDrop(agyEditor, baseline: ceiling.agyEditor, minPercent: 35.0, label: "Antigravity Editor")
        expectDrop(claudeReader, baseline: ceiling.claudeReader, minPercent: 35.0, label: "Claude Reader")
        expectDrop(claudeRoutine, baseline: ceiling.claudeRoutine, minPercent: 35.0, label: "Claude RoutineOp")
        expectDrop(claudeEditor, baseline: ceiling.claudeEditor, minPercent: 35.0, label: "Claude Editor")
        expectDrop(codexReaderChunk.valuesBytes, baseline: ceiling.codexMinChunkedValues, minPercent: 35.0, label: "Codex Reader")
        expectDrop(codexRoutineChunk.valuesBytes, baseline: ceiling.codexMinChunkedValues, minPercent: 35.0, label: "Codex RoutineOp")
        expectDrop(codexEditorChunk.valuesBytes, baseline: ceiling.codexMinChunkedValues, minPercent: 35.0, label: "Codex Editor")

        // Wave 3A-2 + 3B Criterion 3: max-config (All-On Developer) drops >= 15% app-injection, >= 20% with AGENTS.md.
        if lang == .english {
            let agentsBaseline = 23_842
            expectDrop(agyDev, baseline: ceiling.agyDev, minPercent: 15.0, label: "Antigravity Dev")
            expectDrop(claudeDev, baseline: ceiling.claudeDev, minPercent: 15.0, label: "Claude Dev")
            expectDrop(codexDevChunk.valuesBytes, baseline: ceiling.codexDevChunkedValues, minPercent: 15.0, label: "Codex Dev")
            expectDrop(agyDev + agentsBytes, baseline: ceiling.agyDev + agentsBaseline, minPercent: 20.0, label: "Antigravity Dev + AGENTS.md")
            expectDrop(claudeDev + agentsBytes, baseline: ceiling.claudeDev + agentsBaseline, minPercent: 20.0, label: "Claude Dev + AGENTS.md")
            expectDrop(codexDevChunk.valuesBytes + agentsBytes, baseline: ceiling.codexDevChunkedValues + agentsBaseline, minPercent: 20.0, label: "Codex Dev + AGENTS.md")
        }

        log("[\(tag)] AGY dev=\(agyDev) reader=\(agyReader) routine=\(agyRoutine) editor=\(agyEditor) | Claude dev=\(claudeDev) reader=\(claudeReader) routine=\(claudeRoutine) editor=\(claudeEditor) | Codex dev=\(codexDevChunk.valuesBytes)(\(codexDevChunk.chunks)ch) reader=\(codexReaderChunk.valuesBytes)(\(codexReaderChunk.chunks)ch) routine=\(codexRoutineChunk.valuesBytes)(\(codexRoutineChunk.chunks)ch) editor=\(codexEditorChunk.valuesBytes)(\(codexEditorChunk.chunks)ch)")
    }
}

@Test func wave0TwentyTurnAgentModelContextBaseline() {
    // Baseline before Wave 1B: AgentModelContext is injected on every turn (20 of 20 turns).
    struct Case {
        let model: String
        let provider: AgentModelContext.Provider
        let useSubagents: Bool?
        let en20TurnCeiling: Int
        let ru20TurnCeiling: Int
    }
    let cases: [Case] = [
        .init(model: "gemini-4-neon", provider: .antigravity, useSubagents: nil, en20TurnCeiling: 24_080, ru20TurnCeiling: 42_600),
        .init(model: "gemini-4-neon", provider: .antigravity, useSubagents: true, en20TurnCeiling: 29_680, ru20TurnCeiling: 53_700),
        .init(model: "claude-fable-5-2", provider: .claude, useSubagents: nil, en20TurnCeiling: 26_680, ru20TurnCeiling: 47_940),
        .init(model: "claude-opus-4-7", provider: .claude, useSubagents: nil, en20TurnCeiling: 22_000, ru20TurnCeiling: 38_820),
        .init(model: "gpt-6.2-astra", provider: .codex, useSubagents: nil, en20TurnCeiling: 26_780, ru20TurnCeiling: 48_040),
        .init(model: "gpt-6.2-sol", provider: .codex, useSubagents: nil, en20TurnCeiling: 21_920, ru20TurnCeiling: 38_740),
    ]
    for item in cases {
        let enOne = PromptBudgetMeasurement.bytes(AgentModelContext.instructions(
            model: item.model, provider: item.provider, useSubagents: item.useSubagents, language: .english))
        let ruOne = PromptBudgetMeasurement.bytes(AgentModelContext.instructions(
            model: item.model, provider: item.provider, useSubagents: item.useSubagents, language: .russian))
        #expect(enOne * 20 == item.en20TurnCeiling, "EN 20-turn baseline for \(item.model): \(enOne * 20)")
        #expect(ruOne * 20 == item.ru20TurnCeiling, "RU 20-turn baseline for \(item.model): \(ruOne * 20)")

        // Wave 1B deduplication: across 20 unchanged turns, only turn 1 emits the block (95% reduction >= 80%).
        for (lang, baseline) in [(AppLanguage.english, item.en20TurnCeiling), (.russian, item.ru20TurnCeiling)] {
            var cache = AgentModelContextCache<String>()
            var delivered = 0
            for _ in 1...20 {
                let prepared = cache.prepare(session: "s", model: item.model, provider: item.provider,
                                             useSubagents: item.useSubagents, language: lang)
                delivered += prepared.block?.utf8.count ?? 0
                if item.provider == .antigravity {
                    cache.observeTranscript(session: "s", inputTokens: 10_000)
                    cache.complete("s", requireTranscriptConfirmation: true)
                } else {
                    cache.complete("s")
                }
            }
            #expect(delivered == (lang == .english ? enOne : ruOne))
            #expect(delivered * 100 <= baseline * 20, "Expected >=80% 20-turn reduction for \(item.model) [\(lang)]")
        }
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
        chatCaps: nil,
        language: L10n.language
    )
    #expect(actualPrompt == expectedPrompt)
}
