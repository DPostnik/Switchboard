import Foundation

/// App-selected model for one primary-chat turn, never a claim about the provider's resolved backend.
/// Kept out of persistent system instructions so a live model switch cannot leave stale identity there.
public enum AgentModelContext {
    public static let openingMarker = "<switchboard-current-turn-context>"
    public static let closingMarker = "</switchboard-current-turn-context>"

    public enum Provider: Sendable, Equatable { case codex, claude, antigravity }

    /// GPT Astro / Astra of any generation (`gpt-6-astra`, `gpt-6.2-astra`); custom names stay plain models.
    static func isAstra(_ model: String) -> Bool {
        model.range(of: #"^gpt-[0-9]+(\.[0-9]+)?-astra$"#, options: .regularExpression) != nil
    }

    public static func delegatesByDefault(model: String, provider: Provider) -> Bool {
        switch provider {
        case .codex: isAstra(model)
        case .claude: model == "fable" || model.hasPrefix("claude-fable-")
        case .antigravity: false
        }
    }

    public static func instructions(model: String, provider: Provider, useSubagents: Bool? = nil,
                                    skipVerifyBuild: Bool? = nil,
                                    codingWorkerTarget: String? = nil,
                                    visualRoutingGuidance: String? = nil) -> String {
        // Quote identifiers as data, including user-saved custom model names.
        let identifier = String(decoding: (try? JSONEncoder().encode(model)) ?? Data(), as: UTF8.self)
        let selected = model.isEmpty
            ? "No explicit model override was supplied for this turn; the CLI, thread or server selection applies. Do not invent its identifier."
            : "The app-selected model for this turn is \(identifier). Do not ask the user which model is selected."
        let role: String
        if useSubagents == false {
            role = "The user turned off subagents for this chat in Switchboard. This setting overrides standing model-based delegation rules. Perform authorized implementation directly, without subagents."
        } else if useSubagents ?? delegatesByDefault(model: model, provider: provider) {
            let source = useSubagents == true
                ? "The user turned on subagents for this chat in Switchboard. This setting overrides standing model-based delegation rules."
                : "The user's standing model-based delegation instruction applies."
            let delegation: String
            switch provider {
            case .codex, .claude:
                let executor = provider == .codex ? "gpt-6.2-sol (fork_turns: \"none\")" : "Opus 5.6 (model: \"opus\")"
                delegation = "Delegate authorized implementation, including small fixes, to subagents on \(executor). Gather context, plan, coordinate, review, verify and report the result. Discussion and plan-only requests do not require an executor. If required delegation is unavailable, report the blocker."
            case .antigravity:
                delegation = "Delegate authorized implementation, including small fixes, to subagents (invoke_subagent). Gather context, plan, coordinate, review, verify and report the result. Discussion and plan-only requests do not require an executor. If required delegation is unavailable, report the blocker."
            }
            role = source + " " + delegation
        } else {
            role = "This model selection does not itself activate the orchestrator role. Follow the task and the user's delegation instructions."
        }
        let precedence = "Explicit user instructions about delegation for this chat or task take precedence over the Switchboard setting and standing defaults. If the user asks you to do the work yourself, implement it without subagents. If the user specifies an executor model or delegation setup, follow that request within its stated scope and available capabilities. If the request cannot be followed, report the blocker before making any substitution."
        let verifyBuildGuidance: String
        switch skipVerifyBuild {
        case true:
            verifyBuildGuidance = "\nThe user disabled verify build for this chat in Switchboard. This explicit user override takes precedence over AGENTS.md: the scripts/verify-project.py queue and the live check are not needed before committing and pushing. The build and restart remain: when app code changed, commit, run `zsh scripts/build-app.sh` once, push if it succeeds, call `request_app_restart` once, and after the restart confirm the running build with `project_diagnostics` `app`. Do not push after a failed build. All other rules (never commit secrets, docs/, or unrelated changes) still apply."
        case false:
            verifyBuildGuidance = "\nThe user re-enabled verify build for this chat in Switchboard. Standard AGENTS.md rules apply: build, scripts/verify-project.py, live check before pushing, and restart."
        case nil:
            verifyBuildGuidance = ""
        }
        let codingWorkerGuidance: String
        if provider == .antigravity, useSubagents != false,
           let target = codingWorkerTarget?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
            let quotedTarget = String(decoding: (try? JSONEncoder().encode(target)) ?? Data(), as: UTF8.self)
            codingWorkerGuidance = "\nComplex coding delegation (Claude worker \(quotedTarget) via `switchboard_chats:run_coding_worker`): do simple tasks (1–2 files, trivial fixes, config/docs, lookups) directly. For non-trivial coding, explore the codebase first, write a tight spec (goal, exact files, decisions, constraints, verification command), call `run_coding_worker`, and end your turn without editing files — Switchboard wakes you with a report. Delegate ~8–15 files per slice (up to 20 for mechanical edits), one slice after another; each leaves the tree compiling. For a plan in `docs/`, pass `spec_path` instead of its text. Leave `effort` blank for the project's level (default `medium`); set `low` for scripts and mechanical edits, `high` only for architectural core slices. Keep verification fast: `python3 scripts/swift-task.py test --build-only` plus pure unit tests or new/edited `AppUITests` only. On timeout, max_turns, rate_limit or auth error, never blindly repeat the call: inspect the partial diff, then finish directly or delegate a narrower slice. Before `verify-project.py`, skip repeating tests when `verification_status: passed`, `other_changed_during_run: none`, `head_moved: false` and you made no edits; otherwise run only `zsh scripts/test.sh --changed --paths <edited>` (never the full suite — the queue runs it)."
        } else {
            codingWorkerGuidance = ""
        }
        let visualGuidance: String
        if let guidance = visualRoutingGuidance?.trimmingCharacters(in: .whitespacesAndNewlines), !guidance.isEmpty {
            visualGuidance = "\n" + guidance
        } else {
            visualGuidance = ""
        }
        let progressGuidance = provider == .antigravity
            ? "\nDuring long multi-step tasks, keep your update_steps checklist in the user's language and update it as stages change."
            : ""
        return openingMarker + "\nSwitchboard current-turn context:\n" + selected + "\n"
            + "This selection describes the primary chat, not a verified provider backend model. In this chat, new current-turn context replaces older model-selection and subagent settings. Subagents do not inherit this identity or role: if you are a subagent, execute your assigned task directly. Permissions and approval requirements do not change." + "\n" + role + "\n" + precedence + verifyBuildGuidance + codingWorkerGuidance + visualGuidance + progressGuidance + "\n" + closingMarker
    }
}

/// Per-session in-memory deduplication cache for `AgentModelContext.instructions(...)`.
/// Never persisted: cold resume, app restart, fork (new session ID), or worker replacement
/// starts empty and re-emits the full rendered context block on the next turn.
public struct AgentModelContextCache<Session: Hashable & Sendable>: Sendable {
    public struct Prepared: Sendable, Equatable {
        /// Full rendered `AgentModelContext` block when delivery is required, or `nil` when unchanged (0 bytes).
        public let block: String?
        /// SHA-256 hex digest of the full rendered block.
        public let digest: String
    }

    private struct Entry: Sendable {
        var confirmedDigest: String?
        var inFlightDigest: String?
        /// High-water prompt input token count in the current context epoch (Antigravity >25% drop guard).
        var peakInputTokens: Int?
        /// Whether a fresh transcript read confirmed observation of the active turn (Antigravity guard).
        var transcriptConfirmed = false
    }

    private var entries: [Session: Entry] = [:]

    public init() {}

    /// SHA-256 hex digest of the full rendered `AgentModelContext` block.
    public static func digest(_ block: String) -> String {
        SummarySource.hash(Data(block.utf8))
    }

    /// Computes whether `AgentModelContext.instructions(...)` must be included on this turn.
    /// Does not mark the digest as confirmed until `complete(_:requireTranscriptConfirmation:)` runs.
    public mutating func prepare(
        session: Session,
        model: String,
        provider: AgentModelContext.Provider,
        useSubagents: Bool? = nil,
        skipVerifyBuild: Bool? = nil,
        codingWorkerTarget: String? = nil,
        visualRoutingGuidance: String? = nil
    ) -> Prepared {
        let block = AgentModelContext.instructions(model: model, provider: provider, useSubagents: useSubagents, skipVerifyBuild: skipVerifyBuild, codingWorkerTarget: codingWorkerTarget, visualRoutingGuidance: visualRoutingGuidance)
        let digest = Self.digest(block)
        var entry = entries[session] ?? Entry()
        entry.transcriptConfirmed = false
        if entry.confirmedDigest == digest {
            entry.inFlightDigest = nil
            entries[session] = entry
            return Prepared(block: nil, digest: digest)
        }
        entry.inFlightDigest = digest
        entries[session] = entry
        return Prepared(block: block, digest: digest)
    }

    /// Marks the active turn as successfully completed. If the session was invalidated during the turn
    /// (compaction, cancel, error, token drop), `inFlightDigest` is already nil so it is not confirmed.
    /// When `requireTranscriptConfirmation` is true (Antigravity 1.5.26), an unconfirmed/stale transcript
    /// read invalidates the cache so the next turn re-sends the full block.
    public mutating func complete(_ session: Session, requireTranscriptConfirmation: Bool = false) {
        guard var entry = entries[session] else { return }
        if requireTranscriptConfirmation && !entry.transcriptConfirmed {
            entries.removeValue(forKey: session)
            return
        }
        if let pending = entry.inFlightDigest {
            entry.confirmedDigest = pending
            entry.inFlightDigest = nil
        }
        entries[session] = entry
    }

    /// Records a confirmed transcript observation for the active turn, checking for compaction or a
    /// >25% drop in prompt `inputTokens` relative to the previous high-water mark in this context epoch.
    /// Returns `true` when compaction or a >25% input-token drop invalidated the cached digest.
    @discardableResult
    public mutating func observeTranscript(session: Session, inputTokens: Int? = nil, compacted: Bool = false) -> Bool {
        var entry = entries[session] ?? Entry()
        entry.transcriptConfirmed = true
        if compacted {
            entry.confirmedDigest = nil
            entry.inFlightDigest = nil
            entry.peakInputTokens = inputTokens.flatMap { $0 > 0 ? $0 : nil }
            entries[session] = entry
            return true
        }
        if let tokens = inputTokens, tokens > 0 {
            if let peak = entry.peakInputTokens, peak > 0, tokens < peak, 4 * (peak - tokens) > peak {
                entry.confirmedDigest = nil
                entry.inFlightDigest = nil
                entry.peakInputTokens = tokens
                entries[session] = entry
                return true
            }
            entry.peakInputTokens = max(entry.peakInputTokens ?? 0, tokens)
        }
        entries[session] = entry
        return false
    }

    /// Resets cached state for one session (cancel, error, steering, edit, rollback, fork,
    /// checkpoint restore, cold resume, compaction, or worker replacement).
    public mutating func invalidate(_ session: Session) {
        entries.removeValue(forKey: session)
    }

    /// Resets cached state for all sessions (disconnect, account change, stop, new worker).
    public mutating func invalidateAll() {
        entries.removeAll()
    }
}
