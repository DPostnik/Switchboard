import Foundation
import Testing
import ContextCore
import ClaudeAdapter

@Test func currentModelContextDistinguishesSelectionFromBackendAndScopesChildren() {
    for language in [AppLanguage.russian, .english] {
        let astra = AgentModelContext.instructions(model: "gpt-6-astra", provider: .codex, language: language)
        let fable = AgentModelContext.instructions(model: "claude-fable-5-2", provider: .claude, language: language)
        #expect(astra.contains("gpt-6-astra") && astra.contains("gpt-6.2-sol") && astra.contains("fork_turns"))
        #expect(fable.contains("claude-fable-5-2") && fable.contains("Opus 5.6 (model: \"opus\")") && !fable.contains("sonnet"))
        let sol = AgentModelContext.instructions(model: "gpt-6.2-sol", provider: .codex, language: language)
        #expect(!sol.contains("fork_turns") && !sol.contains("gpt-6-astra"))
        let unset = AgentModelContext.instructions(model: "", provider: .codex, language: language)
        #expect(!unset.contains("gpt-6-astra") && !unset.contains("gpt-6.2-sol"))
        let priority = language == .russian
            ? "Явные указания пользователя о делегировании в этом чате или задаче имеют приоритет"
            : "Explicit user instructions about delegation for this chat or task take precedence"
        let directWork = language == .russian ? "выполни её без подагентов" : "implement it without subagents"
        for context in [astra, fable, sol, unset] {
            #expect(context.contains(priority))
            #expect(context.contains(directWork))
        }
        #expect(astra != sol && sol != unset)
        let astra62 = AgentModelContext.instructions(model: "gpt-6.2-astra", provider: .codex, language: language)
        #expect(astra62.contains("gpt-6.2-astra") && astra62.contains("fork_turns"))
        for plain in ["gpt-6.2-sol", "gpt-6.2-astra-preview", "my-gpt-6-astra"] {
            #expect(!AgentModelContext.instructions(model: plain, provider: .codex, language: language).contains("fork_turns"))
        }
    }
    let en = AgentModelContext.instructions(model: "gpt-6-astra", provider: .codex, language: .english)
    #expect(en.contains("not a verified provider backend") && en.contains("Subagents do not inherit this identity or role"))
    #expect(en.contains("Do not ask the user which model is selected"))
    #expect(AgentModelContext.instructions(model: "", provider: .codex, language: .english).contains("No explicit model override"))
    let custom = "custom\"\nmodel"
    let encoded = String(decoding: try! JSONEncoder().encode(custom), as: UTF8.self)
    #expect(AgentModelContext.instructions(model: custom, provider: .codex, language: .english).contains(encoded))
    #expect(!AgentModelContext.instructions(model: "claude-fable-5-2", provider: .codex, language: .english).contains("model: \"opus\""))
}

@Test func explicitSubagentChoiceOverridesModelDefaultInBothLanguages() {
    for language in [AppLanguage.russian, .english] {
        let codexOff = AgentModelContext.instructions(model: "gpt-6.2-astra", provider: .codex, useSubagents: false, language: language)
        let claudeOff = AgentModelContext.instructions(model: "fable", provider: .claude, useSubagents: false, language: language)
        let agOff = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, useSubagents: false, language: language)
        let codexOn = AgentModelContext.instructions(model: "gpt-6.2-sol", provider: .codex, useSubagents: true, language: language)
        let claudeOn = AgentModelContext.instructions(model: "opus", provider: .claude, useSubagents: true, language: language)
        let agOn = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, useSubagents: true, language: language)
        let agDefault = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, useSubagents: nil, language: language)
        let override = language == .russian
            ? "Эта настройка имеет приоритет над постоянными правилами делегирования по модели."
            : "This setting overrides standing model-based delegation rules."
        for context in [codexOn, claudeOn, agOn, codexOff, claudeOff, agOff] {
            #expect(context.contains(override))
        }
        #expect(!AgentModelContext.delegatesByDefault(model: "gemini-4-neon", provider: .antigravity))
        #expect(codexOn.contains("gpt-6.2-sol (fork_turns:"))
        #expect(claudeOn.contains("Opus 5.6 (model: \"opus\")"))
        #expect(agOn.contains("invoke_subagent") && !agOn.contains("fork_turns") && !agOn.contains("model: \"opus\""))
        #expect(!agOff.contains("invoke_subagent") && !agDefault.contains("invoke_subagent") && !agDefault.contains(override))
        #expect(!codexOff.contains("fork_turns"))
        #expect(!claudeOff.contains("model: \"opus\""))
    }
}

@Test(arguments: [nil, false, true] as [Bool?]) func chatStoresExplicitSubagentChoice(choice: Bool?) throws {
    var chat = Chat(id: "chat", projectID: UUID(), title: "Chat", model: "gpt-6.2-astra")
    chat.useSubagents = choice
    let data = try JSONEncoder().encode(chat)
    let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect((fields["useSubagents"] as? Bool) == choice)
    #expect(try JSONDecoder().decode(Chat.self, from: data).useSubagents == choice)
}

@Test func modelContextCacheSendsFirstTurnAndOmitsUnchangedTurns() {
    var cache = AgentModelContextCache<String>()
    let first = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, useSubagents: nil, language: .english)
    let expected = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, useSubagents: nil, language: .english)
    #expect(first.block == expected)
    #expect(first.digest == AgentModelContextCache<String>.digest(expected))

    // Before turn completion, the digest is NOT yet confirmed: a re-prepare still sends.
    let unconfirmed = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, useSubagents: nil, language: .english)
    #expect(unconfirmed.block == expected)

    cache.complete("s1")
    // Subsequent 19 unchanged turns emit 0 bytes (95% reduction over 20 turns).
    var totalBytes = expected.utf8.count
    for _ in 2...20 {
        let next = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, useSubagents: nil, language: .english)
        #expect(next.block == nil)
        #expect(next.digest == first.digest)
        totalBytes += next.block?.utf8.count ?? 0
        cache.complete("s1")
    }
    #expect(totalBytes == expected.utf8.count)
    #expect(totalBytes * 100 <= expected.utf8.count * 20 * 20) // >= 80% reduction
}

@Test func modelContextCacheResetsOnCancelOrError() {
    var cache = AgentModelContextCache<String>()
    let turn1 = cache.prepare(session: "s1", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(turn1.block != nil)
    // Turn 1 cancelled/failed -> invalidate -> Turn 2 re-sends.
    cache.invalidate("s1")
    let turn2 = cache.prepare(session: "s1", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(turn2.block == turn1.block)
    cache.complete("s1")

    // Turn 3 omits, then fails/cancels -> Turn 4 re-sends conservatively.
    let turn3 = cache.prepare(session: "s1", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(turn3.block == nil)
    cache.invalidate("s1")
    let turn4 = cache.prepare(session: "s1", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(turn4.block == turn1.block)
}

@Test func modelContextCacheResendsWhenModelSubagentsOrLanguageChange() {
    var cache = AgentModelContextCache<String>()
    let initial = cache.prepare(session: "s1", model: "gpt-6.2-astra", provider: .codex, useSubagents: nil, language: .english)
    #expect(initial.block != nil)
    cache.complete("s1")

    let modelChanged = cache.prepare(session: "s1", model: "gpt-6.2-sol", provider: .codex, useSubagents: nil, language: .english)
    #expect(modelChanged.block != nil && modelChanged.digest != initial.digest)
    cache.complete("s1")
    let modelUnchanged = cache.prepare(session: "s1", model: "gpt-6.2-sol", provider: .codex, useSubagents: nil, language: .english)
    #expect(modelUnchanged.block == nil)
    cache.complete("s1")

    let subagentsChanged = cache.prepare(session: "s1", model: "gpt-6.2-sol", provider: .codex, useSubagents: true, language: .english)
    #expect(subagentsChanged.block != nil && subagentsChanged.digest != modelChanged.digest)
    cache.complete("s1")
    let subagentsUnchanged = cache.prepare(session: "s1", model: "gpt-6.2-sol", provider: .codex, useSubagents: true, language: .english)
    #expect(subagentsUnchanged.block == nil)
    cache.complete("s1")

    let languageChanged = cache.prepare(session: "s1", model: "gpt-6.2-sol", provider: .codex, useSubagents: true, language: .russian)
    #expect(languageChanged.block != nil && languageChanged.digest != subagentsChanged.digest)
}

@Test func modelContextCacheResetsOnCompactionCheckpointForkAndMidTurnCompaction() {
    var cache = AgentModelContextCache<String>()
    // Mid-turn compaction during Turn 1 clears inFlightDigest so Turn 1 completion cannot confirm it.
    let turn1 = cache.prepare(session: "s1", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(turn1.block != nil)
    cache.invalidate("s1") // compact_boundary / contextCompaction / checkpoint during Turn 1
    cache.complete("s1")
    let turn2 = cache.prepare(session: "s1", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(turn2.block == turn1.block)
    cache.complete("s1")

    // Compaction between turns forces re-send on s1, while unrelated session s2 is unaffected.
    let s2First = cache.prepare(session: "s2", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(s2First.block != nil)
    cache.complete("s2")
    cache.invalidate("s1")
    let s1After = cache.prepare(session: "s1", model: "claude-fable-5-2", provider: .claude, language: .english)
    let s2After = cache.prepare(session: "s2", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(s1After.block != nil)
    #expect(s2After.block == nil)

    // Fork (new session ID) always starts fresh.
    let forked = cache.prepare(session: "s1-fork", model: "claude-fable-5-2", provider: .claude, language: .english)
    #expect(forked.block != nil)
}

@Test func modelContextCacheAntigravityTokenDropOver25PercentForcesResend() {
    var cache = AgentModelContextCache<String>()
    let turn1 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn1.block != nil)
    let drop0 = cache.observeTranscript(session: "ag", inputTokens: 10_000)
    #expect(!drop0)
    cache.complete("ag", requireTranscriptConfirmation: true)

    // Exact 25% drop (10_000 -> 7_500) is NOT >25% and does not falsely invalidate.
    let turn2 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn2.block == nil)
    let drop25 = cache.observeTranscript(session: "ag", inputTokens: 7_500)
    #expect(!drop25)
    cache.complete("ag", requireTranscriptConfirmation: true)
    let turn3 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn3.block == nil)

    // Strictly >25% drop (10_000 -> 7_499) invalidates so the next turn re-sends.
    let dropOver25 = cache.observeTranscript(session: "ag", inputTokens: 7_499)
    #expect(dropOver25)
    cache.complete("ag", requireTranscriptConfirmation: true)
    let turn4 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn4.block != nil)
}

@Test func modelContextCacheAntigravityStaleTranscriptForcesResend() {
    var cache = AgentModelContextCache<String>()
    // Turn 1 completes without any confirmed transcript observation -> invalidated.
    let turn1 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn1.block != nil)
    cache.complete("ag", requireTranscriptConfirmation: true)
    let turn2 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn2.block != nil)

    // Turn 2 confirms transcript -> Turn 3 omits.
    cache.observeTranscript(session: "ag", inputTokens: 5_000)
    cache.complete("ag", requireTranscriptConfirmation: true)
    let turn3 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn3.block == nil)

    // Turn 3 has a stale/unreadable transcript (no observeTranscript) -> Turn 4 re-sends.
    cache.complete("ag", requireTranscriptConfirmation: true)
    let turn4 = cache.prepare(session: "ag", model: "gemini-4-neon", provider: .antigravity, language: .english)
    #expect(turn4.block != nil)
}

@Test func skipVerifyBuildContextInjectionAndCacheInvalidation() throws {
    // Default (nil) adds 0 bytes compared to omitting skipVerifyBuild.
    let baselineEN = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, language: .english)
    let nilEN = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, skipVerifyBuild: nil, language: .english)
    #expect(baselineEN == nilEN)

    let disabledEN = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, skipVerifyBuild: true, language: .english)
    #expect(disabledEN.contains("disabled verify build"))
    #expect(disabledEN.contains("scripts/verify-project.py"))

    let disabledRU = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, skipVerifyBuild: true, language: .russian)
    #expect(disabledRU.contains("отключил проверку сборки (verify build)"))
    // Verify build off skips the queue and the live check; app code still gets one build and one restart.
    for text in [disabledEN, disabledRU] {
        #expect(text.contains("`zsh scripts/build-app.sh`") && text.contains("`request_app_restart`") && text.contains("`project_diagnostics` `app`"))
    }
    #expect(!disabledEN.contains("without running verify build") && !disabledRU.contains("без проверки сборки"))

    let reenabledEN = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, skipVerifyBuild: false, language: .english)
    #expect(reenabledEN.contains("re-enabled verify build"))

    let reenabledRU = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, skipVerifyBuild: false, language: .russian)
    #expect(reenabledRU.contains("снова включил проверку сборки (verify build)"))

    // Cache deduplicates identical skipVerifyBuild and re-emits when toggled.
    var cache = AgentModelContextCache<String>()
    let t1 = cache.prepare(session: "s1", model: "claude-opus-4-7", provider: .claude, skipVerifyBuild: nil, language: .english)
    #expect(t1.block == baselineEN.replacingOccurrences(of: "gemini-4-neon", with: "claude-opus-4-7") || t1.block != nil)
    cache.complete("s1")
    let t2 = cache.prepare(session: "s1", model: "claude-opus-4-7", provider: .claude, skipVerifyBuild: nil, language: .english)
    #expect(t2.block == nil)
    let t3 = cache.prepare(session: "s1", model: "claude-opus-4-7", provider: .claude, skipVerifyBuild: true, language: .english)
    #expect(t3.block?.contains("disabled verify build") == true)
    cache.complete("s1")
    let t4 = cache.prepare(session: "s1", model: "claude-opus-4-7", provider: .claude, skipVerifyBuild: false, language: .english)
    #expect(t4.block?.contains("re-enabled verify build") == true)

    // Chat Codable round-trip & backward compatibility.
    var chat = Chat(id: "c1", projectID: UUID(), title: "Test", model: "claude-opus-4-7")
    #expect(chat.skipVerifyBuild == nil && !chat.isVerifyBuildDisabled)
    chat.skipVerifyBuild = true
    #expect(chat.isVerifyBuildDisabled)
    let decoded = try JSONDecoder().decode(Chat.self, from: JSONEncoder().encode(chat))
    #expect(decoded.skipVerifyBuild == true)

    // ChatDirectory.supportsVerifyBuild detects scripts/verify-project.py.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("verify-support-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    #expect(!ChatDirectory.supportsVerifyBuild(projectPath: tmp.path))
    let scriptsDir = tmp.appendingPathComponent("scripts", isDirectory: true)
    try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
    try Data("#!/usr/bin/env python3\n".utf8).write(to: scriptsDir.appendingPathComponent("verify-project.py"))
    #expect(ChatDirectory.supportsVerifyBuild(projectPath: tmp.path))
}
