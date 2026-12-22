import Foundation
import ContextCore
import AgentContract
import Testing
@testable import ClaudeAdapter

@Test func claudeCatalogIdentifiersAreUniqueAndWellFormed() {
    let ids = ClaudeModel.catalog.map(\.id)
    #expect(ids.count == Set(ids).count)
    for entry in ClaudeModel.catalog {
        #expect(entry.id.hasPrefix("claude-"))
        #expect(entry.id == entry.id.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(!entry.name.isEmpty)
        #expect(!entry.reasoning.title.isEmpty)
    }
}

@Test func claudeCatalogOffersTheCurrentLineup() {
    let current = Set(ClaudeModel.current.map(\.id))
    #expect(ClaudeModel.current.map(\.id) == ["claude-opus-5-6", "claude-fable-5-2"])
    #expect(!current.contains("claude-opus-5-5"))
    #expect(!current.contains("claude-sonnet-5-6"))
    #expect(!current.contains("claude-sonnet-5-5"))
    #expect(ClaudeModel.previous.first?.id == "claude-opus-5-5")
    #expect(ClaudeModel.previous.allSatisfy { !$0.isCurrent })
    #expect(ClaudeModel.current.count + ClaudeModel.previous.count == ClaudeModel.catalog.count)
    #expect(ClaudeModel.entry(for: "claude-opus-5-6")?.reasoning == .always)
    #expect(ClaudeModel.entry(for: "claude-opus-5-5")?.reasoning == .always)
    #expect(ClaudeModel.entry(for: "claude-sonnet-5-6")?.reasoning == .always)
    #expect(ClaudeModel.entry(for: "claude-haiku-4-5") == nil)
    #expect(ClaudeModel.entry(for: "claude-opus-5")?.reasoning == .adaptive)
}

/// The configured string stays authoritative: an unknown model is shown, never rewritten.
@Test func claudeModelTitlesPreserveUnknownIdentifiers() {
    #expect(ClaudeModel.title(for: "claude-opus-5-6") == "Opus 5.6")
    #expect(ClaudeModel.title(for: " claude-opus-5-6 ") == "Opus 5.6")
    #expect(ClaudeModel.title(for: "claude-opus-5-5") == "Opus 5.5")
    #expect(ClaudeModel.title(for: "claude-future-9") == "claude-future-9")
    #expect(ClaudeModel.title(for: "") == L10n.text("По умолчанию", "Default"))
    #expect(ClaudeModel.title(for: "   ") == L10n.text("По умолчанию", "Default"))
    #expect(ClaudeModel.entry(for: "claude-future-9") == nil)
    #expect(ClaudeModel.reasoningTitle(for: "claude-future-9") == nil)
    #expect(ClaudeModel.reasoningTitle(for: "claude-sonnet-5-6") == ClaudeModel.Reasoning.always.title)
}

@Test func claudeMenuTitleNamesTheModelAndItsReasoning() {
    let opus = ClaudeModel.entry(for: "claude-opus-5-6")
    #expect(opus?.menuTitle == "Opus 5.6 · " + ClaudeModel.Reasoning.always.title)
}

@Test func claudeRuntimeConnectsPinnedAndSameBranchVersionsOnly() {
    #expect(ClaudeRuntime.verifiedVersions == [ClaudeRuntime.pinnedVersion])
    #expect(ClaudeRuntime.branch == "2.1")
    #expect(ClaudeRuntime.engine(versionOutput: "2.1.355 (Claude Code)\n") == AgentEngineVersion(version: "2.1.355", verified: true))
    #expect(ClaudeRuntime.engine(versionOutput: "2.1.330 (Claude Code)") == AgentEngineVersion(version: "2.1.330", verified: false, nearestVerified: "2.1.355"))
    for output in ["2.2.0 (Claude Code)", "3.0.0 (Claude Code)", "2.1.355", "2.1.355 (Other)", "(Claude Code)", "2.1.x (Claude Code)", ""] {
        #expect(ClaudeRuntime.engine(versionOutput: output) == nil, "\(output)")
    }
}

@Test func claudeVersionComparisonOrdersDottedComponentsNumerically() {
    #expect(ClaudeRuntime.version("2.1.260", isAtLeast: "2.1.260"))
    #expect(ClaudeRuntime.version("2.1.280", isAtLeast: "2.1.260"))
    #expect(!ClaudeRuntime.version("2.1.260", isAtLeast: "2.1.280"))
    #expect(ClaudeRuntime.version("2.2.0", isAtLeast: "2.1.999"))
    #expect(!ClaudeRuntime.version("2.1.9", isAtLeast: "2.1.10"))
    #expect(ClaudeRuntime.version("2.1", isAtLeast: "2.1.0"))
}

/// The pinned CLI rejects a model its own catalog does not describe, so a model above the pin
/// must not be selectable. Both 5.6 entries require 2.1.354 and are supported on the pinned 2.1.355.
@Test func claudeCatalogGatesModelsAgainstThePinnedRuntime() {
    #expect(ClaudeRuntime.pinnedVersion == "2.1.355")
    for id in ["claude-opus-5-6", "claude-sonnet-5-6"] {
        let entry = ClaudeModel.entry(for: id)
        #expect(entry?.isSupported(by: "2.1.330") == false)
        #expect(entry?.isSupported() == true)
        #expect(ClaudeModel.requirementNote(for: id) == nil)
        #expect(entry?.requirementNote(for: "2.1.330") != nil)
    }
    #expect(ClaudeModel.entry(for: "claude-opus-5-6")?.minimumCLI == "2.1.354")
    #expect(ClaudeModel.entry(for: "claude-sonnet-5-6")?.minimumCLI == "2.1.354")
    #expect(ClaudeModel.entry(for: "claude-opus-5-5")?.minimumCLI == "2.1.280")
    #expect(ClaudeModel.entry(for: "claude-sonnet-5-5")?.minimumCLI == "2.1.292")
    // Every catalog entry is selectable on the pinned build.
    for entry in ClaudeModel.catalog {
        #expect(entry.isSupported())
        #expect(ClaudeRuntime.version(ClaudeRuntime.pinnedVersion, isAtLeast: entry.minimumCLI))
    }
    // A model above the pin stays listed but is reported as unavailable.
    let future = ClaudeModel(id: "claude-future-9", name: "Future 9", reasoning: .always,
                             isCurrent: true, minimumCLI: "9.9.9")
    #expect(!future.isSupported())
    #expect(future.requirementNote()?.contains("9.9.9") == true)
    // Availability of an identifier outside the catalog is proven by execution, not by this list.
    #expect(ClaudeModel.requirementNote(for: "claude-future-9") == nil)
}

@Test func claudeEffortAcceptsOnlyDocumentedLevels() {
    #expect(ClaudeEffort.allCases.map(\.rawValue) == ["low", "medium", "high", "xhigh", "max"])
    #expect(ClaudeEffort.accepted("low") == .low)
    #expect(ClaudeEffort.accepted("xhigh") == .xhigh)
    #expect(ClaudeEffort.accepted("") == nil)
    #expect(ClaudeEffort.accepted(nil) == nil)
    #expect(ClaudeEffort.accepted("ultra") == nil)
    #expect(ClaudeEffort.isDispatchable(nil))
    #expect(ClaudeEffort.isDispatchable(""))
    #expect(ClaudeEffort.isDispatchable("medium"))
    #expect(!ClaudeEffort.isDispatchable("ultra"))
    #expect(!ClaudeEffort.isDispatchable("Low"))
    for level in ClaudeEffort.allCases { #expect(!level.title.isEmpty) }
}

@Test func claudeArgumentsForwardOnlyDocumentedEffortLevels() throws {
    #expect(ClaudeIntegration.version == ClaudeRuntime.pinnedVersion)
    let fullOperator = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    let auto = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false,
                                               permissions: fullOperator, model: "claude-opus-5", effort: nil)
    #expect(!auto.contains("--effort"))
    let low = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false,
                                              permissions: fullOperator, model: "claude-opus-5", effort: "low")
    #expect(low.contains("--effort"))
    #expect(low[low.firstIndex(of: "--effort")! + 1] == "low")
    #expect(try !ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false,
                                             permissions: fullOperator, model: "claude-opus-5", effort: "").contains("--effort"))
    #expect(try !ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false,
                                             permissions: fullOperator, model: "claude-opus-5", effort: "ultra").contains("--effort"))

    let interactive = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false,
                                                  permissions: fullOperator, model: "claude-opus-5", effort: "xhigh")
    #expect(interactive[interactive.firstIndex(of: "--effort")! + 1] == "xhigh")
    #expect(interactive[interactive.firstIndex(of: "--model")! + 1] == "claude-opus-5")
    #expect(try !ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false,
                                         permissions: fullOperator, model: "", effort: nil).contains("--effort"))
}

@Test func claudeDefaultsAreOpus56AtMediumAndRunnableOnThePin() {
    #expect(ClaudeModel.defaultID == "claude-opus-5-6")
    #expect(ClaudeEffort.defaultLevel == .medium)
    #expect(ClaudeModel.entry(for: ClaudeModel.defaultID)?.isSupported() == true)
    #expect(ClaudeModel.resolved(nil) == "claude-opus-5-6")
    #expect(ClaudeModel.resolved("") == "claude-opus-5-6")
    #expect(ClaudeModel.resolved("  ") == "claude-opus-5-6")
    #expect(ClaudeModel.resolved("claude-haiku-4-5") == "claude-haiku-4-5")
    #expect(ClaudeModel.resolved(" claude-future-9 ") == "claude-future-9")
    #expect(ClaudeEffort.resolved(nil) == "medium")
    #expect(ClaudeEffort.resolved("") == "medium")
    #expect(ClaudeEffort.resolved("ultra") == "medium")
    #expect(ClaudeEffort.resolved("low") == "low")
}

@Test func claudeNeverEmitsLegacyChromeFlagAndUsesSwitchboardUserChromeServer() throws {
    let id = UUID().uuidString
    let server = ["-I", "/app/UserChromeRuntime/server.py", "mcp", "--chat-id", "c"]
    let fullOperator = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    let full = try ClaudeIntegration.arguments(id: id, resumed: false, permissions: fullOperator,
                                               model: "", effort: nil, userChrome: true, userChromeServer: server)
    #expect(!full.contains("--chrome"))
    #expect(full[full.firstIndex(of: "--append-system-prompt")! + 1].contains("switchboard_user_chrome"))
    #expect(full[full.firstIndex(of: "--mcp-config")! + 1].contains("switchboard_user_chrome"))
    #expect(!full[full.firstIndex(of: "--append-system-prompt")! + 1].contains("mcp__claude-in-chrome__"))
    #expect(!(try ClaudeIntegration.arguments(id: id, resumed: false, permissions: fullOperator, model: "", effort: nil, userChrome: true)).contains("--chrome"))
    #expect(!(try ClaudeIntegration.arguments(id: id, resumed: false, permissions: editor, model: "", effort: nil, userChrome: true)).contains("--chrome"))
    #expect(!(try ClaudeIntegration.arguments(id: id, resumed: false, permissions: fullOperator, model: "", effort: nil,
                                              scheduled: true, userChrome: true)).contains("--chrome"))
}
