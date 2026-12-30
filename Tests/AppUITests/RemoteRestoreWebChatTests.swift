import Foundation
import Testing
import AgentContract
import AppCore
@testable import AppUI

@Test @MainActor func restoreWebChatMatchesCaseInsensitivelyAndAcrossSharedProjects() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("restore-web-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    var profile = AgentIntegrationFactory.antigravityProfile
    profile.installation = nil
    let connection = profile.connection
    let modelID = "test-model"
    let agent = PlanModelTestAgent(connection: connection, models: [
        AgentModelInfo(id: modelID, displayName: "Test", defaultEffort: "medium", efforts: ["medium", "high"]),
    ])
    let home = root.appendingPathComponent("agent")
    let sourceProject = Project(path: root.appendingPathComponent("Source").path)
    let otherProject = Project(path: root.appendingPathComponent("Other").path)
    var removedProject = Project(path: root.appendingPathComponent("Removed").path)
    removedProject.removed = true
    for project in [sourceProject, otherProject, removedProject] {
        try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
    }

    var otherArchived = Chat(session: .init(connection: connection, nativeID: "other-" + UUID().uuidString),
                             projectID: otherProject.id, title: "Other Archived", model: modelID)
    otherArchived.archived = true
    var removedArchived = Chat(session: .init(connection: connection, nativeID: "removed-" + UUID().uuidString),
                               projectID: removedProject.id, title: "Removed Archived", model: modelID)
    removedArchived.archived = true

    let model = WorkspaceModel(
        agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
        store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil, summaryHome: root.appendingPathComponent("summaries"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = root.appendingPathComponent("plans")
    model.handoffProposalDirectory = root.appendingPathComponent("proposals")
    model.chatArchiveDirectory = root.appendingPathComponent("archive")
    model.state.projects = [sourceProject, otherProject, removedProject]
    model.state.chats = [otherArchived, removedArchived]
    model.state.browserEnabled = false
    model.projectID = sourceProject.id
    await model.connect(connection)

    // Cross-project restore with different UUID casing (e.g. Overview coordinator linking to another shared project).
    let crossCommand = RemoteCommand.restore(owner: "owner", device: "device", project: sourceProject.id.uuidString, chat: otherArchived.id.lowercased())
    #expect(try await model.restoreWebChat(crossCommand) == "submitted")
    #expect(!model.isArchived(otherArchived.id))

    // Removed/unshared project remains rejected.
    let removedCommand = RemoteCommand.restore(owner: "owner", device: "device", project: sourceProject.id.uuidString, chat: removedArchived.id)
    await #expect(throws: RemoteFailure.self) {
        _ = try await model.restoreWebChat(removedCommand)
    }
    #expect(model.isArchived(removedArchived.id))
}
