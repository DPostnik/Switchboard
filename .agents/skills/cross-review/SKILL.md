---
name: cross-review
description: Draft and refine an implementation plan in an Antigravity, Claude, or Codex chat with one to three independent reviews from another model family and optional author/reviewer overrides.
metadata:
  description-ru: Составить план (по умолчанию Gemini 4 Neon High/XHigh) и доработать его за 1–3 ревью (по умолчанию Fable 5.2 High) с возможностью заменить исполнителя и ревьюера.
  description-en: Draft a plan (default Gemini 4 Neon High/XHigh) and revise it after 1–3 reviews (default Fable 5.2 High) with optional author and reviewer overrides.
---

# Cross-review an implementation plan

The user chooses the author by opening the chat on the desired model (typically Antigravity on Gemini 4 Neon High or XHigh; in Antigravity chats on `low`/`medium`, Switchboard raises effort to `high` for this turn unless overridden) or by passing command flags directly after `/cross-review` (or `$cross-review` / `/project:cross-review`):

- `--rounds=1|2|3` (default `2`)
- `--author=<model[:effort]>` or `--executor=<model[:effort]>` (and optional `--author-effort=<effort>` / `--executor-effort=<effort>`) — overrides the author's model/effort for this turn (and provider on a new chat; examples: `neon:xhigh`, `neon:high`, `fable:high`, `opus:high`, `astra:high`, `sol:high`, or bare `xhigh`)
- `--reviewer=<model[:effort]>` (and optional `--reviewer-effort=<effort>`) — overrides the isolated reviewer among the models of any agent of the app (examples: `fable:high`, `opus:high`, `astra:high`, `sol:high`, `neon:high`, or exact model IDs such as `gemini-4-neon`)
- `--resume` — resumes an interrupted or failed cross-review in this chat from the last saved stage without redoing completed rounds

Default reviewer when not overridden: Claude Fable 5.2 High (`claude-fable-5-2`, effort `high`) for Antigravity and Codex authors; GPT-6.2 Astra High (`gpt-6.2-astra`, effort `high`) for Claude authors. Gemini reviews only when the user asks for it.

Use [the planning instructions](references/write-plan.md) to draft the plan in the current chat context. The app supplies these instructions together with this skill when it handles an explicit command. Use the user's task in the command, or the current chat's task when the command has no text. If the prompt includes a saved resume block from an interrupted run, continue from the named stage and do not repeat completed review rounds.

For each remaining round:

1. Call the Switchboard chat tool `review_plan` with `round` and `material`. Include the original task, acceptance criteria, current complete plan and the smallest necessary set of project facts. Omit credentials, unrelated conversation and raw private files. For later rounds, include the disposition of earlier findings. Also pass:
   - `summary` (1–2 concise sentences, max 600 bytes) summarizing what you drafted or revised in this round for the live tracker UI;
   - `feedback_summary` (for round 2+, 1–2 concise sentences, max 600 bytes) summarizing which findings from the previous round were accepted, rejected, and reflected in the plan.
   If the user did not lock the reviewer with a command flag and explicitly asked in this chat for a specific reviewer model or effort, pass `reviewer` and/or `effort` on submission (never on status polls).
2. `review_plan` returns immediately with `{"status": "pending", "round": N, "wakeup": true}`. **Do not poll `review_plan`, do not sleep, and do not run extra commands while waiting.** End your turn immediately after submitting the round and wait for Switchboard to wake this chat automatically with the reviewer's findings (or error/timeout). After a failure or uncertain delivery, stop and retain the latest plan and count of completed reviews. Never resubmit the review or silently substitute another reviewer if the requested reviewer fails.
3. Apply the planning instructions to verify and address the findings. Check for additional gaps yourself. Keep the full revised plan for the next round.

Stop at the chosen number of rounds. Finish in the original chat with the complete plan, the actual reviewer model and effort reported by `review_plan`, a short summary of material changes and any open decisions (and whether to proceed to implementation). Leave implementation for a separate user request. If the tool or reviewer is unavailable, state that the independent reviews did not run and return the draft. A same-provider subagent does not qualify.
