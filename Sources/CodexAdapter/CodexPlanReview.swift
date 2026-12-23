import AgentContract
import ContextCore

/// Codex as author and reviewer of a cross-review.
public enum CodexPlanReview {
    public static let provider = PlanReviewProvider(
        connection: .originalCodex, name: "Codex",
        defaultReviewer: PlanReviewer(connection: .appClaude, model: "claude-fable-5-2"),
        names: ["codex", "openai", "gpt"],
        aliases: ["codex": "gpt-6.2-astra", "astra": "gpt-6.2-astra", "gpt-astra": "gpt-6.2-astra", "gpt-6-2-astra": "gpt-6.2-astra",
                  "gpt-6.2-astra": "gpt-6.2-astra", "sol": "gpt-6.2-sol", "gpt-sol": "gpt-6.2-sol", "gpt-6-2-sol": "gpt-6.2-sol",
                  "gpt-6.2-sol": "gpt-6.2-sol"],
        examples: ["astra", "sol"], modelPrefix: "gpt-",
        titles: ["gpt-6.2-astra": "GPT-6.2 Astra", "gpt-6.2-sol": "GPT-6.2 Sol"])
}
