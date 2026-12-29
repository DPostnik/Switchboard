import AgentContract
import Foundation
import Testing
@testable import AppCore

@Suite struct VisualTaskRoutingTests {
    @Test func settingsDefaultsClampingAndPersistenceRoundTrip() throws {
        let defaults = VisualTaskRoutingSettings.default
        #expect(defaults.enabled)
        #expect(defaults.model == CodingWorkerSettings.defaultModel)

        let blankModel = VisualTaskRoutingSettings(enabled: true, model: "   \n ")
        #expect(blankModel.clamped.model == VisualTaskRoutingSettings.defaultModel)

        let custom = VisualTaskRoutingSettings(enabled: false, model: "claude-sonnet-4-6")
        let data = try JSONEncoder().encode(custom)
        #expect(try JSONDecoder().decode(VisualTaskRoutingSettings.self, from: data) == custom)

        var state = SavedState()
        #expect(state.resolvedVisualTaskRouting == .default)
        state.visualTaskRouting = custom
        let stateData = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(SavedState.self, from: stateData)
        #expect(decoded.resolvedVisualTaskRouting == custom)
    }

    @Test func classifierMatchesVisualImageAndRedesignTasksInEnglishAndRussian() {
        #expect(VisualTaskRouting.matches(title: "UI redesign for Overview cards"))
        #expect(VisualTaskRouting.matches(title: "Create visual mockup for mobile settings"))
        #expect(VisualTaskRouting.matches(title: "Update onboarding", details: "Add Figma wireframe and color palette"))
        #expect(VisualTaskRouting.matches(title: "Fix chat attachments", details: "Crop and compress user images"))
        #expect(VisualTaskRouting.matches(title: "Polish sidebar", summary: "Replace app icon and favicon"))
        #expect(VisualTaskRouting.matches(title: "Update hero asset", files: ["Web/public/hero-banner.webp"]))
        #expect(VisualTaskRouting.matches(title: "Swap logo", files: ["Assets/logo.svg"]))

        #expect(VisualTaskRouting.matches(title: "Редизайн экрана настроек"))
        #expect(VisualTaskRouting.matches(title: "Сделать визуальный макет карточки"))
        #expect(VisualTaskRouting.matches(title: "Работа с изображениями в чате"))
        #expect(VisualTaskRouting.matches(title: "Обновить иконки и логотип приложения"))
        #expect(VisualTaskRouting.matches(title: "Поправить скриншоты", details: "Подготовить новые картинки"))
    }

    @Test func classifierIgnoresNonVisualTasksAndContainerImages() {
        #expect(!VisualTaskRouting.matches(title: "Fix SQLite migration timeout", details: "Add index on chat_id", files: ["Sources/AppCore/AppStore.swift"]))
        #expect(!VisualTaskRouting.matches(title: "Update Docker image to node 22", details: "Bump base image in Dockerfile"))
        #expect(!VisualTaskRouting.matches(title: "Rebuild container images in CI", summary: "Cache OCI image layers"))
        #expect(!VisualTaskRouting.matches(title: "Verify disk image checksum", details: "Validate ISO image and boot image"))
        #expect(!VisualTaskRouting.matches(title: "   ", details: nil, summary: nil, files: []))
    }

    @Test func providerOrderPrioritizesClaudeOnlyWhenEnabledAndMatching() {
        let base: [AgentID] = [.antigravity, .codex, .claudeCode]
        let enabled = VisualTaskRoutingSettings(enabled: true, model: "claude-opus-5-6")
        let disabled = VisualTaskRoutingSettings(enabled: false, model: "claude-opus-5-6")

        #expect(VisualTaskRouting.providerOrder(base: base, settings: enabled, matchesVisualTask: true) == [.claudeCode, .antigravity, .codex])
        #expect(VisualTaskRouting.providerOrder(base: base, settings: enabled, matchesVisualTask: false) == base)
        #expect(VisualTaskRouting.providerOrder(base: base, settings: disabled, matchesVisualTask: true) == base)
        #expect(VisualTaskRouting.providerOrder(base: [.claudeCode, .codex], settings: enabled, matchesVisualTask: true) == [.claudeCode, .codex])

        #expect(VisualTaskRouting.preferredModel(for: .claudeCode, settings: enabled, matchesVisualTask: true) == "claude-opus-5-6")
        #expect(VisualTaskRouting.preferredModel(for: .antigravity, settings: enabled, matchesVisualTask: true) == nil)
        #expect(VisualTaskRouting.preferredModel(for: .claudeCode, settings: enabled, matchesVisualTask: false) == nil)
        #expect(VisualTaskRouting.preferredModel(for: .claudeCode, settings: disabled, matchesVisualTask: true) == nil)
    }

    @Test func coordinatorAndAntigravityGuidanceRespectSettingsAndWorkerAvailability() throws {
        let enabled = VisualTaskRoutingSettings(enabled: true, model: "claude-opus-5-6")
        let disabled = VisualTaskRoutingSettings(enabled: false, model: "claude-opus-5-6")

        let coordinator = try #require(VisualTaskRouting.coordinatorGuidance(settings: enabled))
        #expect(coordinator.contains(#""claude-opus-5-6""#))
        #expect(coordinator.contains("prepare_handoff") && coordinator.contains("create_handoff_plan"))
        #expect(VisualTaskRouting.coordinatorGuidance(settings: disabled) == nil)

        let antigravity = try #require(VisualTaskRouting.antigravityDelegationGuidance(
            settings: enabled,
            codingWorkerTarget: "claude-opus-5-6 (effort: medium)"
        ))
        #expect(antigravity.contains("run_coding_worker"))
        #expect(VisualTaskRouting.antigravityDelegationGuidance(settings: enabled, codingWorkerTarget: nil) == nil)
        #expect(VisualTaskRouting.antigravityDelegationGuidance(settings: enabled, codingWorkerTarget: "   ") == nil)
        #expect(VisualTaskRouting.antigravityDelegationGuidance(settings: disabled, codingWorkerTarget: "claude-opus-5-6 (effort: medium)") == nil)
    }

    @Test func modelContextIncludesVisualRoutingGuidanceAndCacheDetectsToggle() throws {
        let baseline = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity)
        #expect(AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, visualRoutingGuidance: nil) == baseline)

        let guidance = try #require(VisualTaskRouting.coordinatorGuidance(settings: .default))
        let withGuidance = AgentModelContext.instructions(model: "gpt-6.2-sol", provider: .codex, visualRoutingGuidance: guidance)
        #expect(withGuidance.contains(guidance))

        var cache = AgentModelContextCache<String>()
        let turn1 = cache.prepare(session: "coord", model: "gpt-6.2-sol", provider: .codex, visualRoutingGuidance: guidance)
        #expect(turn1.block?.contains(guidance) == true)
        cache.complete("coord")

        let turn2 = cache.prepare(session: "coord", model: "gpt-6.2-sol", provider: .codex, visualRoutingGuidance: guidance)
        #expect(turn2.block == nil)
        cache.complete("coord")

        let turn3 = cache.prepare(session: "coord", model: "gpt-6.2-sol", provider: .codex, visualRoutingGuidance: nil)
        #expect(turn3.block != nil && turn3.block?.contains(guidance) == false)
    }
}
