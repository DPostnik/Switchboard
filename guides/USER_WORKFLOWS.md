# Switchboard User Workflows

Ground truth for how Daniil actually uses Switchboard. **Web** (desktop and phone browsers) is the active UI surface for all new user-facing features, UX improvements, and settings; the native Mac app acts as the local API/host runtime and is not actively developed for UI changes (native iOS is removed). Planning and cross-review chats must validate user-facing changes, autonomous loops, and UX trade-offs against this document.

---

## 1. Product Model: Overview Hub & Three Interaction Layers

**Overview** is the primary hub of Switchboard in the Web client (desktop and phone). Individual project chats are for deep work or inspection, not the only way to find active conversations. All new UI features, UX improvements, and settings surfaces are built in `Web/`; the Mac app serves as the local API/host runtime and is not actively developed for UI changes unless explicitly requested.

Do not burn frontier model tokens on navigation or lookups that belong in 1–2 clicks of UI:
1. **Fast deterministic UI (0 tokens, 1–2 clicks):** instant search across chats and archive (`⌘K` / mobile search icon), project filter selector, Overview digest, Active & Recent interactive chats, autonomy toggle, and focused Decisions modal.
2. **Small / local model (target direction, especially on Mac Studio):** routine summaries, initial `raw` grooming, and lightweight triage without spending frontier quotas.
3. **Frontier Coordinator (assistant):** multi-project planning, orchestration, spawning/steering project chats, and incident recovery.

### Agent-first settings (standing decision)
- Daniil does not manage app or project configuration manually in Settings UI. Configuration changes happen through agent requests (`propose_settings_change` with 1-click user Apply in chat).
- Web Settings and Project Settings stay intentionally minimal: local browser preferences, fast/emergency controls (such as kill switches), and compact read-only summaries.
- Removing unused manual toggles, backup switches, MacBook/SSH setup blocks, or read-only summary clutter from Web Settings is an explicit standing policy — not an accidental loss of capability.

---

## 2. Task Intake, Backlog & Grooming

### Primary intake path
- Almost all new work enters the **backlog** first because agents are usually busy with an active queue:
  - Ideas from videos or SuperWiki: analyze applicability first, then implement.
  - Visual/UI bugs: capture screenshots, attach, and add to backlog.
  - UX annoyances and polish improvements: queue in backlog rather than interrupting active work.
- Direct project chats are used when Daniil actively drives a specific task, discussion, or plan.

### Periodic grooming & question filtering
- Backlog grooming runs periodically in the background so Daniil can clear batched questions during the day and let autonomous execution consume `ready` items in idle/overnight windows.
- **Question filter (reversibility + impact):** ask only about irreversible or high-impact choices (product behavior, UX forks, data/schema, permissions, material scope changes). Resolve minor reversible implementation details using the recommended default and record the choice in the item summary instead of blocking in `needs_decision`.
- **Promotion to `ready`:**
  - Clear `light` items with no questions may auto-promote to `ready`.
  - `medium` and `heavy` items require Daniil's explicit approval before entering `ready`.
  - Items Daniil already explicitly approved as `ready` must not require a second duplicate confirmation in Overview Decisions unless genuine new questions or blockers arise.

### Coordinator engagement modes
- **Directed mode:** when Daniil actively steers work, he asks the Overview Coordinator (or a project chat) to create or adjust a specific plan.
- **Hands-off mode:** Daniil must never have to tell the coordinator "enter autonomous mode". When autonomy toggles are enabled, the coordinator automatically checks for idle capacity and picks up queued/ready work on its own.

---

## 3. Autonomous Execution ("Handle Everything Yourself")

### Presence & inactivity takeover
- While Daniil actively works on Mac / in Switchboard, he stays in charge of active chats. Background execution runs only if machine resources allow (resource contention will ease once Mac Studio runs as a dedicated host).
- After **~5 minutes of user inactivity** on an active chat or the app, the coordinator may take over pending work and chain subsequent steps automatically.

### Queue throughput
- Autonomous execution processes all `ready` tasks sequentially while quotas permit, guarded by a circuit breaker against repeated consecutive failures.
- No artificial per-night task cap: pausing autonomous work means turning off the autonomy toggle.

### Resilience & "Availability Over Perfection"
- **Quota exhausted:** switch automatically to another allowed provider for that project, or pause cleanly until quota resets.
- **Stuck turn or app defect:** do not stall silently for hours. Investigate why the turn or app hung and apply a reversible self-healing fix if needed so the queue keeps moving. Report the incident, chosen fix, and alternative options in the morning digest so Daniil can revise it later — revisiting a reversible fix is cheap; a stalled night is costly.
- **App restart (`request_app_restart`):** drain active work to idle, restart automatically (including when the Mac screen is locked), verify the running build, and resume the queue.
- **Unresolvable task blocker:** move only that blocked item to `needs_decision` with the reason, and continue to the next `ready` item.

### Definition of Done for autonomous flows
An autonomous feature or flow is only "working end-to-end" when:
1. It runs without manual "kick" commands once autonomy is enabled.
2. Every waiting state (`working`, `queued`, `restart_pending`, quota wait) has an explicit timeout, recovery path, or self-healing handoff.
3. Changes pass project verification, install/restart (for Switchboard app code), and live check — or auto-revert cleanly on failure.
4. Outcomes, autonomous fixes, and failures appear in the Overview digest with links to their chats.
5. Successfully completed autonomous chats auto-archive so they do not clutter the sidebar.

---

## 4. Returning, Overview Visibility, Decisions & Archive

### Overview landing screen
Within the first 10 seconds of returning (morning or after a break), Overview must show:
- **Action entry for Decisions:** one clean banner/button (`N Decisions waiting → Start Focus Review`) instead of dense mini-cards.
- **Overnight / Return Digest (4-block Assistant Briefing in Web):** completed tasks with links, post-merge 3-bullet Feature Recap, and Direct-only video guides when available (`Shipped`), autonomous decisions with 1-click Redo (`Decisions Made`), background fixes and self-healing incidents (`Fixed in Background`), and priority-ordered blockers (`Truly Needs You`) with expandable full Decisions/Plan cards before approval.
- **Active & Recent Interactive Chats:** both `Working` chats AND recently active human interactive chats (even after Daniil has read the latest reply) must remain visible in Overview so Daniil does not have to switch to Chats mode to find an ongoing conversation.
- **Overview Coordinator chat** alongside the status workspace.

### Decisions UX (current gap & target)
- **Current pain point:** compact multi-card lists with tiny text, dense metadata, and no way to ask follow-up questions make decision-making painful.
- **Target UX:** a **focused modal flow** over a dimmed background showing **one decision at a time** with large readable typography, fast approve/choose actions, and an inline input field to ask clarifying questions or refine the choice without opening a full separate chat.

### Split auto-archive rules (critical UX invariant)
Never apply the same auto-archive timer to autonomous background jobs and live human conversations:
- **Autonomous / completed plan-step chats:** auto-archive immediately upon successful completion; result and 1-click link stay in the Overview digest.
- **Interactive human chats:** **never auto-archive after 15 minutes of inactivity**, and never force the user to click "protect from auto-archive". Archive only manually, upon explicit handoff/completion, or after a long idle window (e.g., 24–72 hours).
- *(Known UX gap: archived and non-archived chats currently look too similar visually.)*

---

## 5. Boundaries & Trust

### Automatic (when autonomy is enabled)
- Read-only research, builds, tests, lint, periodic grooming (including auto-`ready` for clear `light` items).
- Cleaning already-merged stale local branches per `git-hygiene` rules.
- **Switchboard self-project:** commit, verified push, app build/install, automatic `request_app_restart`, soak/live check, and auto-revert on failure.
- Reversible self-healing fixes for Switchboard hangs/defects to preserve overnight availability (must be reported in the Overview digest).
- Auto-archiving completed autonomous chats.

### Client & external projects (`Project.deliveryBoundary`)
- **Explicit per-project boundary (`own` | `client`):** set in Web Project Settings (narrowing `own -> client` applies anywhere; widening `client -> own` requires Direct Tailscale + confirmation). Own projects keep autonomous `fullCycle` merges/pushes where configured.
- **Client projects (`deliveryBoundary == client`) never push or merge autonomously into `main` or `master`** (enforced in both `AssistantActionGate` and `AutonomyBacklogExecutor`). Always work on a separate feature branch (`branchOnly`), open/update a PR, and wait for Daniil's merge.
- **Multi-project Assistant opt-in (`SavedState.assistantEnabledProjects`):** toggled per project in Web Project Settings (enabling requires Direct + confirmation; disabling works anywhere in 1 click and withdraws unpublished assistant runs back to manual review). Each investigation episode is strictly isolated to its single `projectID`.

### Always wait for Daniil's confirmation
1. **Permission expansion:** new folders outside the project, access presets, Keychain items, sandbox exits. *(Strict for now; revisit after collecting operational data.)*
2. **Destructive actions:** `git push --force`, deleting unmerged or remote branches, database/data drops, deleting existing tests.
3. **External side effects:** messages to people (Discord, email), public releases (`release.sh`), production deploys on client sites, paid actions.
4. **Product/UX forks** in `medium` and `heavy` tasks.
5. **High-risk contracts:** permission model changes (`PERMISSIONS.md`), database migrations, secret handling. *(Strict for now; revisit after collecting operational data.)*

---

## 6. Remote Surfaces: Phone Web & Mac Studio Topology

Native iOS is removed; **Web** (desktop and phone browsers) is the active UI surface for all new user-facing features and settings, while the Mac app acts as the local API/host runtime and is not actively developed for UI changes. Below are the ground-truth Web requirements, confirmed blockers, and Mac Studio host topology.

### Primary phone workflow
- **Overview Coordinator chat** right on the mobile home screen (ask statuses, review what was built, steer work) alongside **0-token fast UI** (search icon, project selector, status pills).
- **Fast Decisions / grooming triage on the go:** pull out the phone, answer queued questions, and let autonomous execution continue immediately.

### Confirmed mobile Web bugs & UX blockers
- **Missing Overview Coordinator chat:** no coordinator chat exists in mobile Web today.
- **Blocking handoff cards:** a handoff card occupies the whole screen, cannot be hidden or collapsed, and blocks scrolling (effectively freezing chat usage). Replace with a sleek collapsible non-blocking plan/handoff pill.
- **Long-chat scroll jump:** slowly scrolling a long chat unexpectedly jumps back to the top after 2–3 scroll gestures.
- **Mac vs Web Overview mismatch:** mobile Overview surfaces "Waiting for you — important" items that are already resolved or absent on Mac.
- **Navigation & chrome clutter:**
  - Replace the standalone "Find in archive" sidebar entry with a clean 0-token search icon/bar.
  - Turn project filtering into a compact dropdown selector instead of an inline list.
  - Move Theme, Language, Notifications, and Logout into a dedicated mobile Settings view.
  - Remove the bottom "Server online / Mac connected" status bar and reduce the oversized empty bottom spacer in the sidebar.
  - Fix New Chat defaulting unexpectedly to SuperWiki.
  - Remove noisy elapsed duration text (e.g. "agent working 8m 30s") from the chat view; keep copy and core composer controls clean.

### Mac Studio ↔ MacBook topology (Flow 1 — Direct Tailscale, Bridge & VS Code)
- **Host & clients:** Mac Studio runs as the always-on execution host (agents, builds, tests, autonomy, dev servers, staged restarts); MacBook drives it directly over Tailscale in Safari/Chrome (`https://<mac-studio>.ts.net[:port]`) with zero Supabase round-trips, while Phone Web stays on Supabase Mobile Remote.
- **Daily MacBook loop (no IDE needed):**
  1. **Direct Tailscale Web:** origin-bound dual-factor auth (`sb_direct_session` cookie + port-isolated `X-Switchboard-Origin-Token`), full Switchboard Web parity, and read-only Diff/File/Media inspection via `DirectFileDrawer` + reused `MessageImages` lightbox.
  2. **`SwitchboardBridge.app` menu-bar helper:** mutual-HMAC tunnel forwarding Mac Studio `AgentServers` ports to MacBook `localhost` (with dual-stack conflict fallback, 1-click port release, and fail-closed UID socket verification) plus 1-click Bridge-relayed native MacBook Terminal (SSH into chat worktree) and VS Code / Cursor / Zed Remote-SSH handoff for occasional code editing.
- **Setup & runbook:** see `docs/macbook-mac-studio-setup.md` (Tailscale MagicDNS + HTTPS certs, Mac Studio headless checklist, VS Code `"remote.autoForwardPorts": false`, SCP Bridge install/upgrade, and SSH pairing recovery).
