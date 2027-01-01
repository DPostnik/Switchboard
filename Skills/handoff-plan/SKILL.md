---
name: handoff-plan
description: Split a multi-step task into a sequential Switchboard handoff plan with isolated chats, explicit acceptance criteria, and step-by-step confirmation cards via `create_handoff_plan` and `complete_handoff_step`.
metadata:
  description-ru: Разбить многошаговую задачу на пошаговый план хендоффов Switchboard с отдельными чатами, критериями приёмки и карточками подтверждения через `create_handoff_plan` и `complete_handoff_step`.
  description-en: Split a multi-step task into a sequential Switchboard handoff plan with separate chats, acceptance criteria, and confirmation cards via `create_handoff_plan` and `complete_handoff_step`.
---

# Switchboard `/handoff-plan`

Create a structured multi-step handoff plan so each stage runs in a fresh chat with a clean context window and explicit user confirmation.

## Rules

1. **Inspect context first.** Read the relevant files or spec document before proposing steps. If the task spans multiple projects, call `list_projects` to get exact registered project names or IDs (arbitrary paths are never accepted).
2. **Design independent, verifiable steps (1–15 steps).**
   - Make each step one cohesive, shippable vertical slice, typically one coding-worker run. Step 1 delivers a minimal working end-to-end path. Avoid mixing 2–3 unrelated tasks in one step; there is no rigid file-count ceiling.
   - Also without `/cross-review`, check the plan against the five gates: end-to-end delivery, user scenarios, state exits, UX/Web sanity, and blast radius with live verification. Details: `.agents/skills/cross-review/references/write-plan.md`, when the project has it.
   - Each step must have a clear scope, concrete files/symbols, and testable `acceptance_criteria`.
   - Keep `title` concise (`<= 240` UTF-8 bytes), `prompt` self-contained (`<= 16 KiB`), `acceptance_criteria` concise (`<= 4 KiB`), and `shared_context` focused (`<= 8 KiB`).
   - If the plan references a spec file in the current repository, pass its repository-relative path in `document_path` (no leading `/`, `~`, `\`, or `..`).
   - **Model:** leave `model` empty (uses the target project's default) unless the user explicitly names a model or a standing routing rule applies (e.g. visual/UI-redesign on Claude Opus); do not switch models/providers on your own. When set, pass `model` (`<= 128` UTF-8 bytes; ID or alias such as `neon`, `opus`, `sol` — provider follows from it, and steps may use different providers).
   - **Effort:** leave `effort` empty for the target project's default (usually `medium`), or set `effort` (`<= 32` UTF-8 bytes) per step by task complexity: `low` for trivial/mechanical/script work, `medium` for standard steps, `high` for complex architectural/core work; use `xhigh` only when the user explicitly asks for it. The user's choice in the UI always takes precedence; never pass permission/add-on fields.
3. **Choose `worktree` deliberately.**
   - In a project with `scripts/verify-project.py`, two or more steps in that one project share one branch and worktree by default (`delivery_policy: "plan_branch"`), whatever `worktree` says. Only the last step parks the branch via `park_branch` for the host release pool; set `release_checkpoint: true` on an earlier step that must park first. Pass `delivery_policy: "per_step"` when each step must ship on its own.
   - Set `worktree: false` when steps work sequentially on the main checkout.
   - Set `worktree: true` when a step should run on an isolated git branch. If consecutive steps in the same project both use `worktree: true`, Switchboard automatically bases step `k+1` on step `k`'s worktree branch.
   - Never instruct a step to run autonomous `git push` or merge unless the target project's own `AGENTS.md` explicitly authorizes it.
4. **Stage the plan with `create_handoff_plan`.**
   - Call `create_handoff_plan` once with `title`, `steps`, and optional `document_path` / `shared_context`.
   - Creating a plan never launches a chat and never enables auto-advance: Switchboard displays the plan bar and a confirmation card for Step 1. Wait for the user to review and click Launch.
   - The result lists the provider, model and effort of each step. If a step has `selection_issue`, tell the user: its card cannot launch until they pick another model or connect the provider.
5. **Completing a step (`complete_handoff_step`).**
   - Inside a step chat, execute only the assigned step.
   - When the step's work and required checks succeed, call `complete_handoff_step` with a concise `summary` (`<= 2 KiB`), optional `commit_sha`, and optional `next_step_notes` (`<= 4 KiB`) for the next step.
   - If blocked, awaiting a user decision, or if checks fail, stop and report the blocker **without** calling `complete_handoff_step`.
