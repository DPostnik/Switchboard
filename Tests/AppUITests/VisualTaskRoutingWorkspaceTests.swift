import AgentContract
import Foundation
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI

@Suite struct VisualTaskRoutingWorkspaceTests {
    @MainActor @Test func workspaceRoutesCoordinatorAndAntigravityGuidanceAndUpdatesSetting() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("visual-routing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = WorkspaceModel(
            agents: [],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil,
            summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
        )

        #expect(model.visualTaskRoutingSettings == .default)

        let agConnection = AgentIntegrationFactory.antigravityProfile.connection
        let codexConnection = AgentConnectionID.originalCodex

        // Coordinator on any provider receives direct-spawn Claude guidance when enabled.
        let coordGuidance = try #require(model.visualRoutingGuidance(
            connection: codexConnection,
            isCoordinator: true,
            useSubagents: nil,
            isInteractive: true,
            codingWorkerTarget: nil
        ))
        #expect(coordGuidance.contains(#""claude-opus-5-6""#) && coordGuidance.contains("prepare_handoff"))

        // Interactive Antigravity chat with coding worker enabled receives Claude-worker delegation guidance.
        let agGuidance = try #require(model.visualRoutingGuidance(
            connection: agConnection,
            isCoordinator: false,
            useSubagents: nil,
            isInteractive: true,
            codingWorkerTarget: "claude-opus-5-6 (effort: medium)"
        ))
        #expect(agGuidance.contains("run_coding_worker"))

        // Respects per-chat subagents-off, missing coding worker, and non-interactive chats.
        #expect(model.visualRoutingGuidance(
            connection: agConnection, isCoordinator: false, useSubagents: false,
            isInteractive: true, codingWorkerTarget: "claude-opus-5-6 (effort: medium)"
        ) == nil)
        #expect(model.visualRoutingGuidance(
            connection: agConnection, isCoordinator: false, useSubagents: nil,
            isInteractive: true, codingWorkerTarget: nil
        ) == nil)
        #expect(model.visualRoutingGuidance(
            connection: codexConnection, isCoordinator: true, useSubagents: nil,
            isInteractive: false, codingWorkerTarget: nil
        ) == nil)

        // Updating the setting to a custom model reflects immediately in Coordinator guidance.
        model.updateVisualTaskRoutingSettings(.init(enabled: true, model: "claude-sonnet-4-6"))
        #expect(model.visualTaskRoutingSettings.model == "claude-sonnet-4-6")
        let updatedCoord = try #require(model.visualRoutingGuidance(
            connection: codexConnection, isCoordinator: true, useSubagents: nil,
            isInteractive: true, codingWorkerTarget: nil
        ))
        #expect(updatedCoord.contains(#""claude-sonnet-4-6""#))

        // Turning the setting off disables guidance everywhere.
        model.updateVisualTaskRoutingSettings(.init(enabled: false, model: "claude-sonnet-4-6"))
        #expect(model.visualRoutingGuidance(
            connection: codexConnection, isCoordinator: true, useSubagents: nil,
            isInteractive: true, codingWorkerTarget: nil
        ) == nil)
        #expect(model.visualRoutingGuidance(
            connection: agConnection, isCoordinator: false, useSubagents: nil,
            isInteractive: true, codingWorkerTarget: "claude-opus-5-6 (effort: medium)"
        ) == nil)
    }

    @Test func settingsSearchIndexesVisualTaskRoutingInRussianAndEnglish() {
        let items = AppSettingsCatalog.entries()
        let ruMatches = SettingsSearch.match(items, query: "редизайн").local
        let enMatches = SettingsSearch.match(items, query: "visual").local
        #expect(ruMatches.contains { $0.id == "general.visualTaskRouting" })
        #expect(enMatches.contains { $0.id == "general.visualTaskRouting" })
    }
}
