import Foundation
import Testing
import AgentContract
import ContextCore
@testable import ACPAdapter

private extension ACPIntegration {
    func configureImageFixture(home: URL) {
        self.home = home
    }
}

@Test func antigravitySessionDirectoryRequiresUUIDAndMatchesExistingCase() throws {
    let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let id = UUID().uuidString.uppercased()
    let brain = AntigravityProfile.geminiDirectory(home: home).appendingPathComponent("antigravity-cli/brain", isDirectory: true)
    let exact = brain.appendingPathComponent(id, isDirectory: true)
    try FileManager.default.createDirectory(at: exact, withIntermediateDirectories: true)

    #expect(AntigravityProfile.sessionDirectory(home: home, sessionID: id)?.path == exact.path)
    #expect(AntigravityProfile.sessionDirectory(home: home, sessionID: "../" + id) == nil)
    #expect(AntigravityProfile.sessionDirectory(home: home, sessionID: "not-a-uuid") == nil)
}

@Test func acpGeneratedImagesStayInsideSessionDirectoryAndIgnoreSymlinksAndSubdirs() async throws {
    let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let sessionID = UUID().uuidString.lowercased()
    let folder = try #require(AntigravityProfile.sessionDirectory(home: home, sessionID: sessionID))
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("scratch"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent(".system_generated"), withIntermediateDirectories: true)

    let first = folder.appendingPathComponent("first.png")
    let second = folder.appendingPathComponent("second (4x5).jpg")
    try Data([1]).write(to: first)
    try Data([2]).write(to: second)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: first.path)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: second.path)
    try Data([3]).write(to: folder.appendingPathComponent("notes.md"))
    try Data([4]).write(to: folder.appendingPathComponent("scratch/temp.jpg"))
    try Data([5]).write(to: folder.appendingPathComponent(".system_generated/hidden.jpg"))
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked.jpg"), withDestinationURL: first)

    let integration = ACPIntegration(profile: AntigravityProfile.profile)
    await integration.configureImageFixture(home: home)

    let found = await integration.generatedImages(sessionID: sessionID)
    #expect(found.map(\.url.lastPathComponent) == ["first.png", "second (4x5).jpg"])
    #expect(await integration.generatedImages(sessionID: "../" + sessionID).isEmpty)
    #expect(await integration.generatedImages(sessionID: UUID().uuidString).isEmpty)

    let item = ACPIntegration.generatedImageItem(second, turn: "turn-1")
    #expect(item.id == "generated-image:second (4x5).jpg")
    #expect(item.turnID == "turn-1")
    #expect(item.kind == "assistant" && !item.showsAuthor && !item.showsCopyControl)
    let blocks = MarkdownBlocks.parse(item.text)
    guard case .image(_, let source) = blocks.first, let parsed = URL(string: source) else {
        Issue.record("Expected standalone Markdown image URL"); return
    }
    #expect(parsed.resolvingSymlinksInPath().path == second.resolvingSymlinksInPath().path)
}

@Test func acpHistoryReconcilesGeneratedImagesByTurnWindowWithoutDuplicates() async throws {
    let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let sessionID = UUID().uuidString.lowercased()
    let folder = try #require(AntigravityProfile.sessionDirectory(home: home, sessionID: sessionID))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

    let img1 = folder.appendingPathComponent("one.jpg")
    let img2 = folder.appendingPathComponent("two.jpg")
    try Data([1]).write(to: img1)
    try Data([2]).write(to: img2)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 150)], ofItemAtPath: img1.path)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 250)], ofItemAtPath: img2.path)

    let existingItem = ACPIntegration.generatedImageItem(img1, turn: "turn-1")
    let turn1 = AgentHistoryTurn(id: "turn-1", items: [existingItem],
                                 startedAt: Date(timeIntervalSince1970: 100), completedAt: Date(timeIntervalSince1970: 180),
                                 duration: 80, isComplete: true)
    let turn2 = AgentHistoryTurn(id: "turn-2", items: [TranscriptItem(id: "turn-2:assistant:1", kind: "assistant", text: "Done")],
                                 startedAt: Date(timeIntervalSince1970: 200), completedAt: Date(timeIntervalSince1970: 280),
                                 duration: 80, isComplete: true)

    let integration = ACPIntegration(profile: AntigravityProfile.profile)
    await integration.configureImageFixture(home: home)

    let reconciled = await integration.attachGeneratedImages(to: [turn1, turn2], sessionID: sessionID)
    #expect(reconciled[0].items.map(\.id) == ["generated-image:one.jpg"])
    #expect(reconciled[1].items.map(\.id) == ["turn-2:assistant:1", "generated-image:two.jpg"])
    #expect(reconciled[1].items.last?.turnID == "turn-2")
}

@Test func acpTurnAttachesTurnIDToUserAssistantThoughtAndToolItems() {
    let prompt = ACPTurn.userItem(turn: "turn-42", text: "Draw")
    #expect(prompt.turnID == "turn-42")
    var turn = ACPTurn(id: "turn-42", cwd: "/tmp", prompt: prompt, attended: true)
    _ = turn.apply("agent_thought_chunk", .object(["content": .object(["type": .string("text"), "text": .string("thinking")])]))
    _ = turn.apply("agent_message_chunk", .object(["content": .object(["type": .string("text"), "text": .string("hello")])]))
    let closed = turn.close(outcome: .completed)
    let emitted = closed.compactMap { payload -> TranscriptItem? in
        if case .item(let item) = payload { return item }
        return nil
    }
    #expect(emitted.first?.kind == "assistant")
    #expect(emitted.first?.turnID == "turn-42")
    #expect(turn.items.allSatisfy { $0.turnID == "turn-42" })
}
