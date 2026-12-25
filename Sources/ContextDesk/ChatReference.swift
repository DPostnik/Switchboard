import AppKit
import Foundation
import AgentContract
import ContextCore
import ContextTranscript

/// Text the user copies from a chat's menu to point another agent at that chat. The chat ID is the one the chat
/// directory tools (`read_chat`) use; the link opens the chat from an answer; the engine session ID finds the native
/// transcript on disk.
@MainActor enum ChatReference {
    static func link(_ chat: Chat) -> String { TranscriptLinks.chatScheme + ":" + chat.id }
    @discardableResult static func copyLink(_ chat: Chat, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(link(chat), forType: .string)
    }
    static func text(_ chat: Chat, projectPath: String?, language: AppLanguage = L10n.language) -> String {
        func text(_ russian: String, _ english: String) -> String { L10n.text(russian, english, language: language) }
        var lines = [text("Чат Switchboard: «\(chat.title)»", "Switchboard chat: \"\(chat.title)\""), text("ID чата: ", "Chat ID: ") + chat.id,
                     text("Ссылка: ", "Link: ") + link(chat)]
        if let session = chat.nativeSession {
            let agent = AgentIntegrationFactory.profiles.first { $0.connection.agent == session.connection.agent }?.productName
                ?? session.connection.agent.rawValue
            lines.append(text("Сессия \(agent): ", "\(agent) session: ") + session.nativeID)
        }
        if let projectPath { lines.append(text("Проект: ", "Project: ") + projectPath) }
        if let worktree = chat.worktree {
            lines.append(text("Рабочая папка (worktree): ", "Working folder (worktree): ") + worktree.workingDirectory
                         + (worktree.branch.map { text(", ветка ", ", branch ") + $0 } ?? ""))
        }
        return lines.joined(separator: "\n")
    }
}
