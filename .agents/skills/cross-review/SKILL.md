---
name: cross-review
description: Draft and refine an implementation plan with two or three independent reviews from a different model family, with the result returned to the calling chat.
metadata:
  description-ru: Составить план и доработать его после двух или трёх проверок моделью другого семейства.
  description-en: Draft a plan and revise it after two or three reviews by a model from another family.
---

# Cross-review an implementation plan

The user chooses the author by opening the chat on the desired model. Switchboard selects the other provider: GPT-6.2 Astra with high effort for Claude authors, or Claude Fable 5.2 for Codex authors. The default is two reviews. Invoke with `--rounds=3` directly after the command to request three.

Use [the planning instructions](references/write-plan.md) to draft the plan in the current chat context. The app supplies these instructions together with this skill when it handles an explicit command. Use the user's task in the command, or the current chat's task when the command has no text.

For each round:

1. Call the Switchboard chat tool `review_plan` with the round number and the `material` field. Include the original task, acceptance criteria, current complete plan and the smallest necessary set of project facts. Omit credentials, unrelated conversation and raw private files. For later rounds, include the disposition of earlier findings.
2. While the tool reports `pending`, call it with the same round number and omit `material` to check the existing request. The tool waits briefly on each check. After a failure or uncertain delivery, stop and retain the latest plan and count of completed reviews. Never resubmit the review.
3. Apply the planning instructions to verify and address the findings. Check for additional gaps yourself. Keep the full revised plan for the next round.

Stop at the chosen number of rounds. Finish in the original chat with the complete plan, a short summary of material changes and any open decisions. Leave implementation for a separate user request. If the tool or reviewer is unavailable, state that the independent reviews did not run and return the draft. A same-provider subagent does not qualify.
