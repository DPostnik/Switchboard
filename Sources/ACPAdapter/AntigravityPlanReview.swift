import AgentContract
import ContextCore

/// Antigravity (Gemini) as author and reviewer of a cross-review.
public enum AntigravityPlanReview {
    public static let provider = PlanReviewProvider(
        connection: AntigravityProfile.connection, name: "Antigravity",
        defaultReviewer: PlanReviewer(connection: .appClaude, model: "claude-fable-5-2"),
        names: ["antigravity", "gemini", "google"],
        aliases: ["antigravity": AntigravityProfile.defaultModel, "gemini": AntigravityProfile.defaultModel,
                  "neon": "gemini-4-neon", "gemini-neon": "gemini-4-neon", "gemini-4-neon": "gemini-4-neon",
                  "carbon": "gemini-4-carbon", "gemini-carbon": "gemini-4-carbon", "gemini-4-carbon": "gemini-4-carbon",
                  "hydrogen": "gemini-4-hydrogen", "gemini-hydrogen": "gemini-4-hydrogen", "gemini-4-hydrogen": "gemini-4-hydrogen"],
        examples: ["neon"], modelPrefix: "gemini-", fallbackEfforts: ["low", "medium", "high", "xhigh"], raisesAuthorEffort: true,
        titles: ["gemini-4-neon": "Gemini 4 Neon"])
}
