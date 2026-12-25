import Foundation
import AgentContract

public enum ClaudeModelDefaults {
    public static let agentID = "claude"
    public static let model = "claude-opus-5-6"
    /// The previous Opus default; stored choices that still name it move once (user decision 2026-12-22).
    public static let previousOpus = "claude-opus-5-5"
}

extension SavedState {
    /// Moves the app default and project Claude defaults from Opus 5.5 to Opus 5.6 once.
    /// Other models, existing chats and later explicit choices stay as they are.
    @discardableResult public mutating func applyClaudeOpus56Default() -> Bool {
        guard claudeOpus56DefaultApplied != true else { return false }
        if claudeModel == ClaudeModelDefaults.previousOpus { claudeModel = ClaudeModelDefaults.model }
        for index in projects.indices where projects[index].chatModels?[ClaudeModelDefaults.agentID]?.model == ClaudeModelDefaults.previousOpus {
            projects[index].chatModels?[ClaudeModelDefaults.agentID]?.model = ClaudeModelDefaults.model
        }
        claudeOpus56DefaultApplied = true
        return true
    }
}
