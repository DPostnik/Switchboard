import AgentContract
import Foundation
import AppCore

/// Claude as author and reviewer of a cross-review.
public enum ClaudePlanReview {
    public static let provider = PlanReviewProvider(
        connection: .appClaude, name: "Claude",
        defaultReviewer: PlanReviewer(connection: .originalCodex, model: "gpt-6.2-astra"),
        names: ["claude", "anthropic"],
        aliases: ["claude": "claude-fable-5-2", "fable": "claude-fable-5-2", "fable-5-2": "claude-fable-5-2",
                  "fable-5.2": "claude-fable-5-2", "claude-fable": "claude-fable-5-2",
                  "opus": "claude-opus-5-6", "opus-5-6": "claude-opus-5-6", "opus-5.6": "claude-opus-5-6", "claude-opus": "claude-opus-5-6",
                  "opus-5-5": "claude-opus-5-5", "opus-5.5": "claude-opus-5-5",
                  "sonnet": "claude-sonnet-5-6", "sonnet-5-6": "claude-sonnet-5-6", "sonnet-5.6": "claude-sonnet-5-6",
                  "claude-sonnet": "claude-sonnet-5-6", "sonnet-5-5": "claude-sonnet-5-5", "sonnet-5.5": "claude-sonnet-5-5"],
        examples: ["fable", "opus"],
        catalog: {
            .init(models: ClaudeModel.catalog.filter { $0.requirementNote() == nil }.map(\.id), efforts: ClaudeEffort.allCases.map(\.rawValue))
        },
        titles: ["claude-fable-5-2": "Claude Fable 5.2", "claude-opus-4-6": "Claude Opus 4.6"],
        // The fixed ID of the app's Antigravity connection; the adapters do not import each other.
        fallbackReviewers: [PlanReviewer(connection: .init(agent: .antigravity, id: UUID(uuidString: "F0362513-6DDA-4E2A-9F74-807F29BCE004")!),
                                         model: "gemini-4-neon")])
}
