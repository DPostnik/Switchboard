import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// The user's answer on a mail card is a real decision, so its ledger row is not an audit observation.
@Test(arguments: [true, false]) @MainActor func mailApprovalIsRecordedAsARealDecision(approve: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite"))
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), capabilityLedger: ledger, summaryResources: nil)
    let project = Project(path: root.path)
    let chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Mail", model: "")
    model.state.projects = [project]; model.state.chats = [chat]
    let request = MailWriteRequest(chatID: chat.id, action: "send", to: ["a@example.com"], cc: [], bcc: [], subject: "Hi", bodyPreview: "Text")
    let answer = Task { await model.approveMailWrite(request) }
    for _ in 0..<500 where model.appApprovalContinuations.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    let action = try #require(model.pending.first { $0.threadID == chat.id })
    #expect(!action.interaction.canAllowTurn && !action.interaction.canAllowChat)
    #expect(action.interaction.approvalMetadata == AgentApprovalMetadata(
        toolName: "switchboard_mail.mail_send", capability: .connectorWrite, askReason: "connectorWrite", executionMode: .noBoundary,
        sandboxBypassRequested: nil, rawCommand: nil, authoritativeWorkingDirectory: nil, sessionTemporaryRoot: nil, mcpServer: MailBroker.serverName))
    await model.answer(action, result: approve ? .allowOnce : .deny)
    #expect(await answer.value == approve)
    await ledger.flush()
    let row = try #require(try await ledger.recent(days: 1).first { $0.tool == "switchboard_mail.mail_send" })
    #expect(!row.audit && row.decision == (approve ? .allowed : .denied) && row.reason == "connectorWrite")
}
