import Foundation
import AppCore
import AgentContract

@MainActor extension WorkspaceModel {
    func saveMailAccount(_ config: MailAccountConfig, password: String?) async {
        state.mailAccount = config
        if let password, !password.isEmpty {
            _ = await MailKeychain.saveAsync(password: password, account: config.normalizedEmail)
        }
        await MailBroker.shared.configure(account: config)
        persist()
    }

    func removeMailPassword(for email: String) async {
        _ = await MailKeychain.deleteAsync(account: email)
        await MailBroker.shared.configure(account: state.mailAccount)
    }

    func approveMailWrite(_ request: MailWriteRequest) async -> Bool {
        guard !shuttingDown,
              let chat = chat(request.chatID),
              let session = try? sessionForChat(request.chatID) else { return false }
        let project = self.project(chat.projectID)
        let roleID = project.map { chat.resolvedRole(in: $0, catalog: roleCatalog).id } ?? (chat.roleID ?? AgentRoleID.developer)
        let agentName = session.connection.agent.rawValue
        let reason = request.action == "draft"
            ? L10n.text("Сохранить черновик письма", "Save email draft")
            : L10n.text("Отправить письмо", "Send email")
        var lines = [L10n.text("Кому: ", "To: ") + request.to.joined(separator: ", ")]
        if !request.cc.isEmpty { lines.append(L10n.text("Копия: ", "Cc: ") + request.cc.joined(separator: ", ")) }
        if !request.bcc.isEmpty { lines.append(L10n.text("Скрытая копия: ", "Bcc: ") + request.bcc.joined(separator: ", ")) }
        lines.append(L10n.text("Тема: ", "Subject: ") + request.subject)
        if !request.bodyPreview.isEmpty {
            lines.append("")
            lines.append(String(request.bodyPreview.prefix(400)))
        }
        let tool = "switchboard_mail.mail_\(request.action)"
        let interaction = AgentInteraction(
            id: UUID(),
            session: session,
            turn: runs[request.chatID]?.turnID,
            kind: .approval(canAllow: true),
            reason: reason,
            details: lines.joined(separator: "\n"),
            canAllowTurn: false,
            auditSource: "switchboard_mail.\(request.action)",
            origin: .tool,
            canAllowChat: false,
            approvalMetadata: .init(toolName: tool, capability: .connectorWrite, askReason: "connectorWrite", executionMode: .noBoundary,
                                    sandboxBypassRequested: nil, rawCommand: nil, authoritativeWorkingDirectory: nil,
                                    sessionTemporaryRoot: nil, mcpServer: MailBroker.serverName)
        )
        let action = PendingAction(interaction: interaction, threadID: request.chatID)
        pending.append(action)
        refreshDockBadge()
        let approved = await withCheckedContinuation { continuation in
            appApprovalContinuations[interaction.id] = continuation
        }
        let record = AgentCapabilityRecord(
            tool: tool,
            capability: .connectorWrite,
            target: request.to.joined(separator: ", "),
            decision: approved ? .allowed : .denied,
            turn: runs[request.chatID]?.turnID,
            reason: "connectorWrite"
        )
        await capabilityLedger.record(CapabilityDecision(
            chatID: request.chatID,
            runID: nil,
            projectID: chat.projectID,
            roleID: roleID,
            agent: agentName,
            record: record,
            audit: false
        ))
        return approved
    }
    /// The agent of new chats. One that does not connect at launch connects when it is chosen.
}
