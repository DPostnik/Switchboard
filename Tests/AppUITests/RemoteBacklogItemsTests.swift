import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@Suite("RemoteBacklogItems")
struct RemoteBacklogItemsTests {
    @MainActor
    private static func makeModel(folder: URL) -> (model: WorkspaceModel, project: Project) {
        let model = WorkspaceModel(
            store: AppStore(file: folder.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("cap.sqlite")),
            summaryResources: nil,
            jobStore: JobStore(file: folder.appendingPathComponent("jobs.json"))
        )
        model.worktrees = GitWorktrees(root: folder.appendingPathComponent("worktrees"))
        model.autonomyBacklogExecutor.bootSettleDelay = .zero
        model.autonomyBacklogExecutor.safetyInterval = .seconds(3600)
        var project = Project(path: folder.appendingPathComponent("Repo").path)
        project.autonomyMode = .off
        model.state.projects = [project]
        model.state.browserEnabled = false
        return (model, project)
    }

    @Test @MainActor func storeReadsProjectsEvenWithAutonomyOffAndPublishesStructuredItems() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-backlog-items-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let (model, project) = Self.makeModel(folder: folder)
        let first = BacklogHostItem(
            source: "hub",
            title: "Display backlog cards on Overview",
            details: "Render open backlog tasks with readiness and effort.",
            readiness: "ready",
            effort: "medium",
            section: "Switchboard",
            file: "wiki/backlog.md",
            itemKey: "key-1",
            contentHash: "hash-1"
        )
        var second = BacklogHostItem(
            source: "local",
            title: "Clarify empty state copy",
            details: nil,
            readiness: "needs_decision",
            effort: nil,
            section: "UI",
            file: "BACKLOG.md",
            itemKey: "key-2",
            contentHash: "hash-2"
        )
        second.pendingClose = true
        let duplicate = BacklogHostItem(
            source: "local",
            title: "Clarify empty state copy",
            details: "Second occurrence with same key",
            readiness: "raw",
            effort: "light",
            section: "UI",
            file: "BACKLOG.md",
            itemKey: "key-2",
            contentHash: "hash-3",
            duplicateTitle: true
        )

        model.backlogOverview.listOverride = { _ in
            BacklogHostSnapshot(items: [first, second, duplicate], sources: ["local", "hub"])
        }
        await model.backlogOverview.refreshAll(model: model)

        let published = model.remoteBacklogItems(projectID: project.id)
        #expect(published.count == 3)
        #expect(published[0] == RemoteBacklogItem(
            id: "key-1",
            title: "Display backlog cards on Overview",
            details: "Render open backlog tasks with readiness and effort.",
            section: "Switchboard",
            source: "hub",
            readiness: "ready",
            effort: "medium",
            file: "wiki/backlog.md",
            pendingClose: nil
        ))
        #expect(published[1].id == "key-2")
        #expect(published[1].readiness == "needs_decision")
        #expect(published[1].pendingClose == true)
        #expect(published[2].id == "key-2#2")
        #expect(published[2].effort == "light")

        let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString], useCache: false)
        let remoteProject = try #require(snapshot.projects.first { $0.id == project.id.uuidString })
        #expect(remoteProject.backlogItems == published)
        #expect(remoteProject.backlogItemsOmitted == nil)
    }

    @Test @MainActor func snapshotCapsPublishedBacklogItemsAndReportsOmittedCount() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-backlog-cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let (model, project) = Self.makeModel(folder: folder)
        let total = RemoteBacklogItem.projectLimit + 4
        let hostItems = (0..<total).map { index in
            BacklogHostItem(
                source: "local",
                title: "Task \(index)",
                details: "Details \(index)",
                readiness: "raw",
                effort: "light",
                section: "Core",
                file: "BACKLOG.md",
                itemKey: "key-\(index)",
                contentHash: "hash-\(index)"
            )
        }
        model.backlogOverview.listOverride = { _ in
            BacklogHostSnapshot(items: hostItems, sources: ["local"])
        }
        await model.backlogOverview.refreshAll(model: model)

        let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString], useCache: false)
        let remoteProject = try #require(snapshot.projects.first { $0.id == project.id.uuidString })
        #expect(remoteProject.backlogItems?.count == RemoteBacklogItem.projectLimit)
        #expect(remoteProject.backlogItemsOmitted == 4)
    }

    @Test @MainActor func storePrunesRemovedProjectsOnRefresh() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-backlog-prune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let (model, project) = Self.makeModel(folder: folder)
        model.backlogOverview.listOverride = { _ in
            BacklogHostSnapshot(items: [
                BacklogHostItem(source: "local", title: "Keep", readiness: "raw", itemKey: "k1", contentHash: "h1"),
            ], sources: ["local"])
        }
        await model.backlogOverview.refreshAll(model: model)
        #expect(model.remoteBacklogItems(projectID: project.id).count == 1)

        model.state.projects[0].removed = true
        await model.backlogOverview.refreshAll(model: model)
        #expect(model.remoteBacklogItems(projectID: project.id).isEmpty)
    }
}
