import AgentContract
import AppCore
import Foundation
import Testing
@testable import AppUI

@Suite @MainActor struct BatchPoolHandlingTests {
    /// A repository with `main`, and a chat in a linked worktree with one commit on it.
    @MainActor private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        var repository: String { root.appendingPathComponent("repo").path }
        var worktree: String { root.appendingPathComponent("slot").path }
        let model: WorkspaceModel
        let chatID: String

        init() async throws {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("repo/scripts"), withIntermediateDirectories: true)
            model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store/store.sqlite")), summaryResources: nil)
            let project = Project(path: root.appendingPathComponent("repo").path)
            var chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "T", model: "")
            chat.roleID = AgentRoleID.developer
            chat.worktree = ChatWorktree(path: root.appendingPathComponent("slot").path, branch: "work")
            chatID = chat.id
            model.state.projects = [project]; model.state.chats = [chat]
            model.batchPoolDirectory = root.appendingPathComponent("pool")
            model.autonomyBacklogExecutor.protectedPaths = {
                try AutonomyProtectedPaths(url: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent(AutonomyProtectedPaths.repositoryPath))
            }
            let id = project.id
            model.autonomyBacklogExecutor.hostProjectID = { id }
            try await git(["init", "-q", "-b", "main"], in: repository)
            try write("scripts/verify-project.py", "", in: repository)
            try write("CHANGELOG.md", "# Log\n", in: repository)
            try await commit(in: repository)
            try await git(["worktree", "add", "-q", "-b", "work", worktree], in: repository)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        @discardableResult func git(_ arguments: [String], in folder: String? = nil) async throws -> String {
            try await AutonomyGit.text(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"] + arguments, in: folder ?? worktree)
        }
        func write(_ path: String, _ text: String, in folder: String? = nil) throws {
            let file = URL(fileURLWithPath: folder ?? worktree).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        @discardableResult func commit(in folder: String? = nil) async throws -> String {
            try await git(["add", "-A", "-f"], in: folder); try await git(["commit", "-q", "-m", "c"], in: folder)
            return try await git(["rev-parse", "HEAD"], in: folder)
        }
        func park(manual: Bool? = nil, chat: String? = nil) async -> BatchPoolReply {
            await model.answerBatchPoolRequest(.init(id: "r", sourceChatID: chat ?? chatID, title: "Title", needsManualLive: manual, verifyHint: "Look", expiresAt: .infinity))
        }
        func entries() async throws -> [BatchPoolEntry] { try await model.autonomyIntake.ledger.batchPoolEntries(projectID: model.state.projects[0].id) }
    }

    @Test func anIntegratorWithoutItsJobParksNothing() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        try fixture.write("Notes.txt", "1"); try await fixture.commit()
        fixture.model.state.chats[0].batchIntegratorBatchID = "batch"
        #expect(await fixture.park().status == .refused)
        #expect(try await fixture.entries().isEmpty)
    }

    @Test func theAppPinsTheCommitItFindsAndReplacesTheEarlierOne() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        let base = try await fixture.git(["rev-parse", "HEAD"])
        #expect(await fixture.park().message == BatchPoolCandidate.Refusal.nothingToPark.message)
        try fixture.write("Notes.txt", "1")
        #expect(await fixture.park().message.contains("Notes.txt"))
        let first = try await fixture.commit(), parked = await fixture.park()
        #expect(parked.status == .parked && parked.pinnedHeadSHA == first && parked.baseSHA == base && parked.needsManualLive == false && parked.superseded == 0)
        #expect(await fixture.park().status == .unchanged)
        // A yellow file and app code, whatever the agent says.
        try fixture.write("Sources/AppUI/MobileRemoteHost.swift", "")
        let second = try await fixture.commit(), again = await fixture.park(manual: false)
        #expect(again.pinnedHeadSHA == second && again.needsManualLive == true && again.superseded == 1)
        let entries = try await fixture.entries()
        #expect(entries.map(\.status) == [.withdrawn, .ready] && entries.map(\.fastLane) == [true, false])
        #expect(entries.allSatisfy { $0.ownerID == SlotOwnerID.chat(fixture.chatID) && $0.patchID != nil && $0.verifyHint == "Look" })
    }

    @Test(arguments: ["CHANGELOG.md", "docs/plan.md", "Web/.env.local", ".gitmodules", "link"])
    func aForbiddenFileIsRefusedAlsoWhenALaterCommitRemovesIt(path: String) async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        try fixture.write("Notes.txt", "1")
        let clean = try await fixture.commit()
        if path == "link" { try FileManager.default.createSymbolicLink(atPath: fixture.worktree + "/link", withDestinationPath: "/etc/hosts") } else { try fixture.write(path, "x") }
        try await fixture.commit()
        #expect(await fixture.park().status == .refused)
        try await fixture.git(["rm", "-q", "-r", "--cached", "."]); try await fixture.git(["read-tree", clean])
        try await fixture.git(["commit", "-q", "-m", "back"]); try await fixture.git(["reset", "-q", "--hard"]); try await fixture.git(["clean", "-fdqx"])
        let reply = await fixture.park()
        #expect(reply.status == .refused && !reply.message.isEmpty)
        #expect(try await fixture.entries().isEmpty)
    }

    @Test func onlyADeveloperChatInItsOwnLinkedWorktreeMayPark() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        try fixture.write("Notes.txt", "1"); try await fixture.commit()
        let usual = fixture.model.state.chats[0]
        func refused(_ change: (inout Chat) -> Void) async -> Bool {
            var chat = usual; change(&chat); fixture.model.state.chats[0] = chat
            return await fixture.park().status == .refused
        }
        for role in [AgentRoleID.reader, AgentRoleID.editor, AgentRoleID.routineOperator] { #expect(await refused { $0.roleID = role }, "\(role)") }
        #expect(await refused { $0.worktree = nil })
        #expect(await refused { $0.worktree?.poolDetached = true })
        #expect(await refused { $0.autonomyBacklogItemKey = "item" })
        #expect(await refused { $0.archived = true })
        #expect(await fixture.park(chat: "missing").status == .refused)
        fixture.model.state.chats[0] = usual
        fixture.model.state.chats[0].worktree?.poolOwnerID = SlotOwnerID.plan("p1")
        #expect(await fixture.park().status == .parked)
        let entry = try #require(try await fixture.entries().first)
        #expect(entry.ownerID == "plan:p1" && entry.sourceKind == .handoffPlan)
    }

    @Test func aRequestFileIsTakenOnceAndAnswered() async throws {
        let fixture = try await Fixture(); defer { fixture.remove() }
        try fixture.write("Notes.txt", "1"); try await fixture.commit()
        let folder = fixture.model.batchPoolDirectory, id = UUID().uuidString
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let request = folder.appendingPathComponent(id + ".request.json"), answer = folder.appendingPathComponent(id + ".response.json")
        try JSONEncoder().encode(BatchPoolRequest(id: id, sourceChatID: fixture.chatID, title: "T", expiresAt: Date().timeIntervalSince1970 + 60)).write(to: request)
        fixture.model.processBatchPoolRequests()
        #expect(!FileManager.default.fileExists(atPath: request.path))
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: answer.path) { try await Task.sleep(for: .milliseconds(20)) }
        let reply = try JSONDecoder().decode(BatchPoolReply.self, from: Data(contentsOf: answer))
        #expect(reply.id == id && reply.status == .parked)
    }
}
