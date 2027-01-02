# Channel 3: App-owned MCP tools, coordinator & Overview

Companion guide to [`PERMISSIONS.md`](../../PERMISSIONS.md) (§1, §4, §5). State described: 2027-01-02.

## App-owned MCP servers (`SwitchboardMCPServers.allAppServers`)

All channel 3 servers run outside the external boundary behind the MCP relay (`SandboxRuntime/`), with per-chat scope and consent.

| Server | Gate | Purpose |
| --- | --- | --- |
| `switchboard_browser` | `permissions.effective.browser != .off` | Isolated Switchboard browser (`BrowserRuntime/`) + parked tabs (`browser_assist`) + session import (`browser_import_session`) |
| `switchboard_user_chrome` | `browser == .appAndUserChrome`, `!scheduled`, valid grant | User's own Chrome via extension (`UserChromeRuntime/`); per-chat tab leases, sensitive-field blocks, chunked upload, ref-only batch |
| `switchboard_mail` | `connectors != .off` and mail enabled (never coordinator); scheduled `Routine operator` only with the job's `allowRemoteConnectors` | Mail broker (`MailRuntime/`); silent reads, interactive `PendingAction` approval card for `mail_draft`/`mail_send` (`--allow-writes`, `connectorWrite`, `audit: false`) |
| `switchboard_memory` | Global `semanticMemoryEnabled` opt-in (default off), `!scheduled`, non-audit/non-worker chats, verified `funes` binary (`SemanticMemoryPolicy.grant`) | Local offline semantic recall (`FunesRuntime/`); read-only `memory_recall`/`memory_get`/`memory_sessions`/`memory_status` physically isolated per `Project.memoryScope` (default `isolated`; Overview coordinator read-only to `personal` only; `memory` override parameter rejected). The group changes in the project settings or by a settings proposal (`memoryScope`); the global switch changes only by a settings proposal (`semanticMemory`). The user applies each proposal |
| `switchboard_chats` | Interactive `.chatDirectory` chats or scheduled diagnostics | Cross-chat reading, search, diagnostics, host log/restart, handoffs, handoff plans, cross-review, backlog, app state, schedule control, coding worker, coordinator archive |

## `switchboard_chats` CLI flags (`ChatDirectory.Flag`)

| Flag | Gate / scope | Tools / behavior unlocked |
| --- | --- | --- |
| `--snapshot` | Interactive chats (omitted when `scheduled == true`) | `list_chats`, `read_chat` |
| `--index` | Interactive chats (omitted when `scheduled == true`) | `search_chats`, `chat_outline`, `read_messages` |
| `--recipe` | Chat-search chats only | Search instructions handoff |
| `--root` | Interactive chats (omitted when `scheduled == true`) | `inspect_chat` (app data folder) |
| `--references` | Scoped reference-only chats | Limits `inspect_chat` to referenced chats |
| `--diagnostics-project` | Roles with shell (`Developer`, `Routine operator`, `Operator`) | `project_diagnostics` (`preflight`, `all`, `load`, `heavy_tasks`, `app`, `limits` + `cliPath`, `<= 8 000` B) |
| `--host-app` | Project containing running app bundle or verified git worktree | Enables host tools (`app_log`; `request_app_restart` unless `--no-restart` or `--pool-no-restart`) |
| `--log-subsystem` | Paired with `--host-app` | Unified log subsystem for `app_log` |
| `--no-restart` | `scheduled == true` (2026-12-25) or internal `autonomy-fix-worker` (2026-12-26) | Keeps `app_log`, removes and refuses `request_app_restart` |
| `--pool-no-restart` | Interactive Developer/Operator chats in a Switchboard linked worktree (`batchPoolDir != nil && worktreeMainRoot != nil`, 2026-12-31) | Removes and refuses `request_app_restart`, keeps `app_log` and `run_autonomy_self_check` |
| `--handoff-inbox` | Regular interactive chats | `list_projects`, `prepare_handoff` (staging card only) |
| `--handoff-plans` | Regular interactive chats (with `--handoff-inbox` + `--root`) | `create_handoff_plan`, `complete_handoff_step` |
| `--cross-review-inbox` | Interactive Antigravity/Claude/Codex chats | `start_cross_review` (queues `/cross-review` on clean turn end) |
| `--plan-review` | Active `/cross-review` turn only | Ephemeral `review_plan` tool |
| `--backlog-project` | Regular interactive chats | `list_backlog` (project root) |
| `--backlog-project-name` | Paired with `--backlog-project` | Project name for backlog matching |
| `--backlog-hub` | When `SavedState.backlogHub` is configured | Central hub root (validated against `SharedRoots.refusal` and symlinks) |
| `--backlog-hub-file` | Paired with `--backlog-hub` | Backlog markdown path inside hub |
| `--backlog-hub-inbox` | Optional hub inbox folder | Writes hub items as `mode: send` inbox notes |
| `--backlog-allow-writes` | Writable roles (`Editor`, `Developer`, `Routine operator`, `Operator`) and the Overview coordinator (`allowsWrites(_:coordinator:)`) | `add_backlog_item`, `update_backlog_item`, `close_backlog_item` (`Reader` stays read-only) |
| `--app-state` | Interactive built-in `Developer` and `Operator`, and the Overview coordinator (`appStateAllowed(roleID:coordinator:)`) | `list_scheduled_jobs`, `get_scheduled_job`, `get_project_settings`, `usage_summary`, `query_capability_ledger`, `get_account_limits`, `query_ui_actions`, `assistant_decision_history` (`assistant_decisions` of `autonomy-ledger.sqlite`, redacted), `search_chats.scheduled`, enriched `inspect_chat` (`PRAGMA query_only=ON`) |
| `--schedule-control` | Interactive built-in `Operator` (`scheduleWriteAllowed`, with `--app-state`) | `create_scheduled_job`, `update_scheduled_job` via `ScheduleControl` atomic mailbox, including the `allow_remote_connectors` opt-in |
| `--coding-worker` | Interactive Antigravity built-in `Developer`/`Operator` (`codingWorkerAllowed`, enabled in settings, `useSubagents != false`, never coordinator) | `run_coding_worker` (per-chat `coding-workers/<chatID>/` outside sandbox) |
| `--chat-archive` | Current interactive Overview coordinator only (`id == coordinator.chat?.id`) | `archive_chat`, `unarchive_chat` (`chat-archive-requests/` outside sandbox) |
| `--auto-archive-control` | Same as `--app-state`: interactive built-in `Developer` and `Operator`, and the Overview coordinator (`appStateAllowed(roleID:coordinator:)`); never without `--app-state`, never with `--references` | `configure_auto_archive` (`auto-archive-control-requests/` outside sandbox) |
| `--cold-offload-control` | Same as `--auto-archive-control`: never without `--app-state`, never with `--references` | `cold_offload` (`cold-offload-control-requests/` outside sandbox) |
| `--settings-proposals-dir` | Same as `--app-state`, with a valid `--chat`; never without `--app-state`, never with `--references` | `propose_settings_change` (writes one proposal file into the chat's own folder of `settings-proposals/`, outside sandbox) |
| `--chat-control` | Current interactive Overview coordinator only (`id == coordinator.chat?.id`), with `--chat-control-token-file` | `send_chat_message`, `stop_chat`, `continue_chat`, `set_chat_model`, `list_pending_access_requests`, `decide_access_request`, `launch_handoff`, `launch_plan`, `pause_plan`, `resume_plan`, `set_plan_auto_advance`, `append_plan_step`, `update_plan_step`, `advance_plan_step` (`coordinator-chat-control-requests/` outside sandbox) |
| `--chat-control-token-file` | Paired with `--chat-control` | `0600` file with the token of this launch and coordinator chat; read by the server at each call |
| `--coordinator` | Overview coordinator chat | Short defaults in `list_backlog` and `inspect_chat` (`12 000` B ceiling) |
| `--autonomy-self-check` | Interactive built-in `Developer`/`Operator` with `--host-app` (`autonomySelfCheckAllowed`; never with `--no-restart`, `--references` or `--coordinator`) | `run_autonomy_self_check` (`autonomy-self-check/` mailbox outside sandbox) |
| `--batch-pool` | Interactive built-in `Developer`/`Operator` in a project with `scripts/verify-project.py` (`batchPoolAllowed`; never with `--references` or `--coordinator`) | `park_branch` (`batch-pool-requests/` mailbox outside sandbox) |
| `--assistant-investigator` | Server of an assistant that investigates one project only (`assistantInvestigatorArguments`); no ordinary chat gets it. The folder must hold `scope.json`, or the server does not start | `git_readonly_status`, `git_readonly_log`, `git_readonly_show`, `git_readonly_diff` (`HostGitReadOnlyMailbox` outside sandbox); removes every tool that writes or controls, and limits the chat tools to the project |

Transport and formatting flags (excluded from functional gate checks): `--chat`, `--language`, `--max-observation-bytes`.

## Standing rules for channel 3 tools

- **Always-on cross-chat reading & scheduled exclusion (2026-12-11, 2026-12-25):** every interactive
  chat with `.chatDirectory` (Claude, Codex, Antigravity) gets read-only `list_chats`, `read_chat`,
  `search_chats`, `chat_outline`, `read_messages`, `inspect_chat` without per-chat permission or
  Operator upgrade (accepted consequence: cross-chat prompt injection; chat text stays marked as
  data). Scheduled runs (`scheduled == true`) get NO cross-chat tools and NO `request_app_restart`
  (`--no-restart`; server refuses the call too), keeping only `project_diagnostics` and (in
  Switchboard's own project) `app_log`; roles without diagnostics (`Reader`, `Editor`) get no
  `switchboard_chats` server.
- **Autonomy self-check (`run_autonomy_self_check`, 2026-12-29):** the agent picks only `action`
  (`run`/`status`), a fixed `scenario`, a `run_id` and `wait_seconds` (`<= 60`); the server never starts
  a process. The app takes the request once and runs its own binary with `--autonomy-self-check` in
  `~/Library/Application Support/Switchboard-self-check/<run_id>/` (`0700`, deleted at the end, on abort
  and at the next start). That process refuses to run on the real data folder and opens no window, port or
  Keychain item. Worker, reviewer, app build and restart are scripted; the executor, `protected-paths.json`,
  `nono --block-net` tests and `git merge --ff-only` on a local fixture repository are real. One run at a
  time (`rig_busy`) in one heavy slot (`heavy_slot_busy`); a restart request aborts it. Scheduled runs,
  autonomous workers, the coordinator, `Reader`, `Editor`, `Routine operator`, custom roles and other
  projects never get it. Scenarios: `green_pipeline`, `yellow_branch_ready`, `red_non_blocking`,
  `self_healing_priority` (a P1 incident and a confirmed backlog item at once: the repair starts, restarts and merges first) and `all`.
- **Settings proposals (channel 4, extended 2027-01-01):** a proposal may change every non-secret app
  setting (`semanticMemory`, `turnProgressAutoSummary`, `codingWorker`, `visualTaskRouting`,
  `autonomyEnabled`, `autonomySelfHealing`, shared roots, backlog hub) and project setting (roles,
  default add-ons, sandbox, `.env` reading, sets, folders, commands, Keychain items, SSH targets,
  domains, cookie sites, MCP servers, models, coding worker, autonomy, memory group). Agents never
  apply anything: the user's Apply on the Mac or Web is the only way in. Invalid values are refused
  with a line in `skipped`, never adjusted; the app computes each MCP fingerprint from `.mcp.json`.
  - **Typed request (`propose_settings_change`, `settings_proposals.py`, 2027-01-01):** the preferred way where
    `--app-state` is on; other chats keep writing JSON to `$SWITCHBOARD_SETTINGS_PROPOSALS`, and both use the same
    format and review. The tool takes strict snake_case fields (1-32 projects, `reason` up to 300 characters, 64 KiB),
    refuses unknown fields without repeating their names, and writes `prop-<12hex>.json` (`0600`, atomic, no symlinked
    folder). It applies nothing and has no `chat` field: the folder comes from the app
    (`SettingsProposalInbox.ensureChatFolder`), which maps it to the chat, so an agent cannot name another author.
  - **Risk** (`SettingsProposalReview.risk`, from the effective diff only, never agent text):
    `boundary` if any item adds or widens a grant, raises autonomy or self-healing, changes the
    backlog hub, or touches the autonomy commands and path lists; roles are `safe` only when
    `ProjectAccessChangePolicy.isStrictlyNarrowerRole`. Removing the last allowed domain is `boundary`,
    because an empty list opens the network. Removals, downgrades to read-only, models, coding worker,
    memory and summaries are `safe`. The risk is a label and never skips Apply.
  - **Host-only, always refused:** mail account, SQLite backup, proxy credentials, watchdog digest,
    circuit breaker, rclone/OAuth, Direct Tailscale keys, Keychain secret values, grant origins
    (`SettingsProposalSecrets`). Only the field name is reported. SSH key names stay on the Mac.
  - **Web routing** (`RemoteSettingsProposals`): a chat publishes requests that touch its own project or
    only app settings; only the Overview coordinator may ask for other projects alone. The chat's
    project and every target must be shared. A handle expires when a target project, an app setting,
    the file or the chat changes.
- **Cross-project / task handoff staging (2026-12-17):** `list_projects` and `prepare_handoff`
  (`--handoff-inbox`, outside every sandbox) create no chat, execute nothing, and grant no
  cross-project access (invariants 1 and 5); the user clicks Launch or Dismiss on
  `HandoffProposalCard`, consuming the staged file once durably saved (invariant 13).
- **Replacing an unlaunched card or plan (2026-12-25):** the optional `replaces` of `prepare_handoff`
  and `create_handoff_plan` names a `proposal_id` or `plan_id` of the same chat. It only withdraws
  what waits for the user and grants nothing. The server refuses targets of another chat and
  launched, closed, cancelled, finished or already replaced ones, and a plan with a launched
  unfinished step. It writes the new files first, then `replacedAt`/`replacedByID` into the old
  file, so a failure keeps the old target. The app turns `replacedAt` of a plan into
  `HandoffPlanControl.closedAt` once; only the user can restore the plan. The launch gate rejects a
  replaced card or plan. Both tools return `open_cards`.
- **Multi-step handoff plans & opt-in `autoAdvance` (2026-12-19, 2026-12-20):** `create_handoff_plan`
  and `complete_handoff_step` (`additionalProperties: False` rejects `auto_advance`, add-on/permission
  grants, or unknown fields; `steps_json` exclusive with `steps`; optional per-step `model`/`effort`
  sanitized and overridden by manual UI selection). Plan files (`0600` inside `0700`, `<= 1 MiB`)
  live outside every sandbox under `flock`; app-owned control state (`stepOverrides` for `model`,
  `effort`, user-chosen `roleAddOns`) stays in `metadata.sqlite`. Previous step reports wrap in
  `<previous-step-report-<12hex> untrusted-data="true">`. Every step launch passes one `@MainActor`
  launch gate without auto-retry (invariant 13). Only the user opts into `autoAdvance` or grants
  per-step `userChrome`/`mail` add-ons (macOS or Web) after read-only review, binding SHA-256
  `planImmutableDigest`, per-step digests (`v3` with explicit `roleAddOns`), and `roleProfileDigest`
  (SHA-256 of role ID, `acceptsExtraRoots`, sorted-key profile). `Operator` is blocked from opting
  in or auto-launching. Security pauses (`planModified`, `proposalMismatch`, `roleChanged`) require
  re-approval; `boundaryCrossing` pauses for manual launch before resuming in the new
  `(project, role)` boundary. Editing/skipping a `pending` step writes atomically under `flock` and
  pauses `autoAdvance` with `planModified`.
  - **Plan branch (`delivery_policy`, `release_checkpoint`, 2026-12-31):** `plan_branch` is the default for two or more
    steps in one project; a cross-project or single-step plan is always `per_step`. The app applies it only in a project with
    `scripts/verify-project.py`. All steps then work in one warm slot of `plan:<planID>` on one branch, and archiving a step's
    chat keeps the slot. It is given back when the plan is finished, cancelled, closed or replaced and none of its chats
    needs the folder. The step prompt forbids `park_branch`, queue submission, install and restart in intermediate steps; a
    checkpoint (the last step by default) parks the branch via `park_branch` (forbidding `verify-project.py` queue submission
    and `request_app_restart` from the `--pool-no-restart` slot). `verify-project.py` also refuses `submit-files`,
    `submit-commits` and `install` from a `slot-*` linked worktree unless `--solo` is explicitly passed. This is an
    instruction/script guard, not a grant or a block: tools and rights stay the same.
    `plan_branch` and an explicit `release_checkpoint` are part of the approved digests, so changing them needs a new
    approval; plans without them keep their digests. Between steps auto-advance needs a new commit and a clean tree
    (`stepNotDone`) instead of a merge into `HEAD`.
- **Plan cross-review (`start_cross_review` & `review_plan`, 2026-12-21, 2026-12-23):** interactive
  Antigravity/Claude/Codex chats receive `start_cross_review` (`--cross-review-inbox`, owner-only
  `cross-review-requests/` outside every sandbox; bounded task, rounds 2–3, at most one pending
  request per chat). Switchboard consumes the request once (invariant 13) and queues `/cross-review`
  on clean turn end without an extra click (accepted consequence: prompt-gated, so erroneous calls
  can spend isolated reviewer tokens). An active `/cross-review` authorizes ephemeral `review_plan`
  (ephemeral exchange folder outside project grants; bounded text, optional `summary`/
  `feedback_summary` `<= 600` B, locked CLI flags, unknown targets fail closed; `wakeup: true` with
  one idempotent wakeup per round into `cross-reviews/<chatID>/<reviewID>` `0700` and
  `Chat.crossReview`). Stopping, failing, finishing, or resetting immediately revokes `review_plan`.
  Scheduled turns and chat-search chats stay excluded.
  - **Reviewer access (2026-12-29):** on Claude, Codex and Antigravity a reviewer runs inside `nono` with
    the author chat's folder read-only: no shell, file writes (`research/` included), extra roots, Keychain
    items, `.env*`, web search or browser. The only MCP server is `switchboard_chats` behind the relay, with
    `list_backlog` alone (`planReviewProjectAccess`). The budget is 15 (`PlanReview.maxReadOnlyTurns`):
    turns on Claude (`--max-turns`), tool calls on Codex and Antigravity.
  - **Claude:** `--tools Read,Glob,Grep`, `--permission-mode dontAsk`, `shell: .off`. Exception:
    `denyShellExecution` stays `false`, because the token launcher is a zsh script; the CLI has no shell tool.
  - **Codex:** `denyShellExecution: true`, `shell_tool` and `unified_exec` off, every other configured MCP
    server disabled and the enabled list checked before the turn. A server request, or any item except
    `list_backlog`, stops the review. Gap: Codex 0.160.0 reads files only through `commandExecution`, so
    without a shell its reviewer has `list_backlog` and the supplied material, not the project files.
  - **Antigravity:** `denyShellExecution: true`; `read` and `search` calls and `list_backlog` run. A
    permission request gets `allow_once` only for the structured `switchboard_chats`/`list_backlog` call
    without a shell command; every other call, request or elicitation stops the review.
  - **Fallback:** when `nono` is unavailable or refuses the plan, the review runs without tools in the empty
    `.plan-review-workspace`, and the reason is logged. Project access never leaves `nono`. Antigravity runs
    that review only inside `nono` too, so without the helper it fails before anything is sent.
- **Cross-agent coding worker (`run_coding_worker`, 2026-12-22):** interactive Antigravity chats in
  built-in `Developer`/`Operator` (when enabled in App/Project Settings, default Claude Opus 5.6
  medium, `--max-turns 45`, 20-min timeout, `useSubagents != false`, never coordinator). `server.py`
  validates bounded typed fields (`additionalProperties: False`, `<= 65536` UTF-8 bytes), rejects
  concurrent runs per chat (`active.json`), writes `<id>.request.json` (`0600`), and returns
  `wakeup: true`. `decisions`/`constraints` items hold up to 6000 code points; optional `spec`
  (`<= 16000`) and `spec_path` (`<= 500`, relative to the workspace) carry longer plans, and blank or
  `null` values count as absent. Optional `effort` (`low`, `medium`, `high`, `xhigh`, `max`; anything else is
  refused as `effort_invalid`) may go one level above the project's resolved setting
  (`CodingWorkerSettings.resolveEffort`, unknown setting = `medium`); a higher request runs at that ceiling and
  the report adds `effort_clamped_from`. More than 20 `files` returns a non-blocking `warning`. Refused calls
  add a line with a fixed reason code, time and chat ID (never argument text) to
  `coding-workers/<chatID>/rejections.jsonl` (`0600`, lock + atomic replace, last 500). Before the
  launch the app checks `spec_path` again: an existing regular file whose real path is inside the
  worker's folder; otherwise no CLI starts and the chat gets the reason. The path grants no access.
  Switchboard consumes each file once (invariant 13) and runs
  `ClaudeCodingWorkerRunner` (`--no-session-persistence`, `--max-turns`, timeout,
  `ProcessGroupTerminator`) with the parent chat's exact `AgentPermissionProfile` and workspace
  (same `nono` boundary or fail-closed unattended CLI Seatbelt fallback; before launching under
  `nono`, checks `ClaudeHome` OAuth `remainingLifetime > max(10 min, timeoutSeconds + 5 min)` and
  proactively refreshes on the host via `ClaudeOAuthRefresher` with atomic `/usr/bin/security -i`
  Keychain update, or refuses launch early with `.authError` if refresh fails; `policy.hooks`
  enforcing `Bash` + own-subagent `SendMessage`, approved project MCP servers only, `AskUserQuestion`
  disallowed and denied before `unrestricted`, ledger attributed to parent `chatID`, minimal
  diagnostics-only `switchboard_chats` without `run_coding_worker`). Ten changes revoke running
  workers at once (invariant 10): `updateProjectRoles`, `selectRole`, `toggleAddOn`, mobile
  `configure` (role/add-on change), applied settings proposal (desktop/phone), `updateSharedRoots`,
  `updateCodingWorkerSettings`, `updateProjectCodingWorker`, project deletion, chat deletion.
  The runner derives `BASH_DEFAULT_TIMEOUT_MS` (25% of the run, 30-300 s) and `BASH_MAX_TIMEOUT_MS`
  (50%, 60-600 s) from the timeout. The report separates `worker_changed_files` (edit-tool calls),
  `other_changed_during_run` (including the worker's own Bash edits and moved `HEAD`) and
  `preexisting_dirty_files` by read-only git state (`--no-optional-locks`, no fsmonitor) before and
  after the run, and gives `verification_status` (`passed`, `passed_then_modified`, `failed`,
  `in_flight`, `ran_unverified`, `not_run`; a backgrounded, piped or chained command never passes) and,
  on `failed`, `timed_out` or `max_turns`, a redacted `last_command_tail`. With `--app-state`,
  `get_project_settings` shows the resolved non-secret `coding_worker` (app-wide and per project: `enabled`,
  `model`, `effort`, `max_turns`, `timeout_seconds`), and `usage_summary` `coding_workers` adds verification
  counts, capped and timed-out runs, attribution totals and refused calls by reason code (a bounded read of
  `coding-workers/*/rejections.jsonl` that follows no symlink). While
  `stoppingWorkers` or running, turns/new workers wait in queue. Boot cleans up orphaned `cw:`
  workers by PID + start time. Completion/escalation/timeout/cancel/auth-or-rate-limit queues one
  idempotent wakeup in `<coding-worker-report-<12hex> untrusted-data="true">` (app-exit interruption
  wakes once on next launch; user stop does not). Scheduled jobs, chat-search, `Reader`, `Editor`,
  `Routine operator`, coordinator, and non-Antigravity chats stay excluded.
- **Project backlog (`list_backlog`, `add_backlog_item`, `update_backlog_item`, `close_backlog_item`,
  2026-12-19, 2026-12-26):** paths strictly from project root and `SavedState.backlogHub` (validated
  against `SharedRoots.refusal` and symlinks, invariant 2); returned items marked `untrusted_data: true`.
  Open statuses: `raw`, `needs_decision`, `waiting_external`, `ready`, `deferred`; an untagged item has
  none, and `add_backlog_item` without a `status` writes `raw`. `update_backlog_item` re-reads under `flock`, refuses an ambiguous title and a changed
  `expected_content_hash`, and never moves `needs_decision` to `ready` for an agent (invariant 5).
  `ChatDirectoryRuntime/backlog.py` is the only writer of backlog files and never opens SQLite; the app
  runs it as `backlog.py --host-update` and `--host-close` (`WorkspaceModel+Backlog.swift`), with `--allow-promotion` only
  for a decision it saw the user make: a click (`userUI`) or a user turn of the coordinator
  (`userCoordinatorTurn`). That provenance is never a tool argument and lives only in `backlog_work_items` of
  `autonomy-ledger.sqlite`; a `[ready]` tag without it counts as `needs_decision`. Ledger reasons (tool
  `autonomy_backlog`): `autonomyBacklogStatusUpdated`, `autonomyBacklogPromotionRefused`.
  The app also runs `backlog_inbox_reconciler.py`, which applies hub inbox notes without a model. A note is agent-writable
  data, so by itself it never makes an item `ready`. With `--approvals-stdin` (2027-01-02) the app passes the user-confirmed
  `ready` decisions of that ledger, each bound to section, title and the content hashes before and after the change; only an
  exactly matching `update` is applied. New items that ask for `ready` and `waiting_external` items are still refused.
  It moves a note to `inbox/done/` without an edit only when it is a `close` note whose single target in its section is
  already `[x]`; every other refused note stays and is shown with a redacted preview. Its `--archive-note` runs only for a
  user click (Web `archive_inbox_note`: one listed `.md` basename, no links).
- **Switchboard state & schedule control (`--app-state`, `--schedule-control`, 2026-12-19, 2026-12-21):**
  `--app-state` strictly for interactive built-in `Developer`/`Operator` and the coordinator (all-project read scope,
  `PRAGMA query_only=ON`, `untrusted_data: true`, redaction, non-secret metadata only, invariant 11;
  Antigravity gets `--max-observation-bytes 9000`). `--schedule-control` strictly for interactive
  built-in `Operator` (`ScheduleControl` atomic claim/receipt mailbox; `roleID`, `precondition`,
  `route`, one-time runs, deletion stay owner-only in UI; no auto-retry, invariant 13).
- **Settings reading (`get_project_settings`, extended 2027-01-02):** every field is allowlisted in `projects.py`. `app`
  (`include_app`, default true) has the coding worker, visual task routing, semantic memory, autonomy switches (including
  `assistant_mode`), shared roots, backlog hub and auto-archive; `turn_progress_auto_summary` is `null` because the app keeps
  it in its preferences, which the tool does not read. Projects add the memory group, autonomy mode, `delivery_boundary`
  (`own` default, unknown fails closed to `client`), `assistant_enabled`, `allow_offline_backlog_worker`, commands and path
  lists, `ssh_targets` (host, user and port; never the key name) and `mcp_servers` (`approved`, and `available` names from a
  regular, non-symlink `.mcp.json` of at most 64 KiB; never commands, URLs or environment values). Mail, backup, proxy and
  OAuth secrets never appear.
- **Account limits (`get_account_limits`, `--app-state`, 2026-12-27):** `limits.py` reads only `account-limits.json`, a `0600`
  file of its own in the data folder, never `chat-directory.json`, so chats without `--app-state` cannot reach it. The app
  writes provider, state, windows and low windows; no email, account label, account ID or token. `refresh: true` puts a
  request in `account-limits-refresh/` (`0700`, outside every sandbox): the app asks the connected agents at once, waits at
  most 5 s and asks each at most once a minute. It changes nothing else and starts no turn. Without an answer the tool returns
  the stored limits with `refresh_status: timeout`. The app also refreshes every 15 minutes.
- **Coordinator state (`list_chats` with `include_coordinator_state`, 2026-12-27):** offered and accepted only with both `--app-state`
  and `--coordinator`; any other call with the argument is refused. `chats.py` reads `coordinator-state.json` (`0600`, at most 4 KB,
  no symlinks), a file of its own like `account-limits.json`: open decisions, active and queued plans, running tasks, recent events.
  The app redacts the titles; the answer always has `untrusted_data: true`, `age_seconds` and `content_age_seconds`. It changes nothing.
- **Overview coordinator & archive (`OverviewCoordinator.swift`, `ChatArchiveHandling.swift`,
  2026-12-24, 2026-12-26):** ordinary chat of the backlog hub (else first visible project) with a
  strict `Reader` role on Claude, Codex and Antigravity, whatever role the project or the stored chat
  has (`Chat.resolvedRole`, `AgentRole.profile(for:coordinator:)`): no shell, no file writes (no
  `research/`), no connectors, extra roots, Keychain items, proxy credentials or `RoleAddOn`; network,
  web search and the app browser stay. It changes state only through its tools here: backlog writes,
  handoffs and plans, archive and chat control; it also gets `--app-state` and cross-review, never
  diagnostics, `app_log`, restart, schedule control or a coding worker. An ordinary `Reader` chat gets
  none of these exceptions. Accepted residual risk: Codex approximates the missing shell with its
  read-only sandbox. Role cannot be changed from composer or phone; picker lists only `.chatDirectory`
  agents with empty `unmet` (no fallback); new conversation/provider switch refused while undecided
  cards, queued messages, parked tabs, background work, coding workers, cross-reviews, limit-resume,
  or restart-wait are open. Never auto-archived, refuses `keepActive` removal and `skipVerifyBuild`,
  skips `TurnChecks`, deduplicates older active coordinators on boot, refuses unarchiving while an
  active coordinator exists or its project is hidden, never gets `run_coding_worker`.
  Coordinator-only `archive_chat`/`unarchive_chat` (`--chat-archive`, `id == coordinator.chat?.id`)
  removes the request before acting (invariant 13), refuses waiting/running/queued/scheduled-continuation
  chats and coordinators, needs a turn of the user, requires `allow_unfinished_plan_step` after user confirmation (instruction-gated;
  nothing deleted, reversible via `unarchive_chat`, event log names coordinator).
- **Auto-archive setting (`configure_auto_archive`, `auto_archive.py`, 2026-12-30):** reads or changes the
  app-wide switch and inactivity timeout; the only arguments are `enabled` and `timeout_minutes`
  (20, 60, 240, 1440 or 4320). The app removes the request (`0600` in `0700`, no symlinks) before acting
  (invariant 13), then checks the calling chat again: role by `appStateAllowed`, not archived, no active
  scheduled run, no autonomous backlog item. The coordinator needs a turn of the user. Reversible; nothing
  is archived by the call itself.
- **Offload of old sessions (`cold_offload`, `cold_offload.py`, 2027-01-02):** `status`, `run`, `cancel` and
  `reset_skipped` (optional `include_pending_retries`), the same actions as in the backup settings; no chat, path
  or remote is an argument. The app removes the request (`0600` in `0700`, no symlinks) before acting
  (invariant 13) and checks the calling chat again like `configure_auto_archive`. The coordinator needs a turn of
  the user for every action except `status`. `run` is refused without a connected Google Drive and an exported
  recovery key; local files go only after a verified upload, and the next message restores the session.
- **Assistant investigator (`--assistant-investigator`, `git_readonly.py`, `HostGitReadOnlyHandler.swift`, 2027-01-01, multi-project 2027-01-02):**
  read-only and one project at a time, parameterized for any project in `SavedState.assistantEnabledProjects` (`ChatDirectory.assistantInvestigatorArguments`, `WorkspaceModel.assistantInvestigatorAccess`, `AssistantInvestigator`, and `HostGitReadOnlyHandler.Scope.enabledProjects` all refuse removed or un-enabled projects; `--host-app` is attached only for Switchboard's own project). The app writes the episode's single project to `scope.json` (`0600` in `0700`); the agent cannot name
  another one even if other projects are also enabled, and the server resets every option outside `INVESTIGATOR_OPTIONS`. `list_chats`, `read_chat`,
  `search_chats`, `chat_outline`, `read_messages` and `inspect_chat` refuse a chat of another or an unknown project;
  the backlog comes without the hub. The app removes a request before acting (invariant 13), checks its project again
  and runs hardened git without a shell: single commits only (no ranges, trees, blobs, `refs/replace/` or backup refs),
  an optional integrity check of a clone, no external diff or textconv. Secret files, and both sides of a rename or
  copy that touches one, are left out and named in `omitted_secret_files`; the rest is redacted, then cut to 16 384
  bytes, and is untrusted data.
  An adapter runs the investigation as one isolated request (`.assistantInvestigatorV1`,
  `AgentAssistantInvestigationAccess`) and only inside the external boundary: project `readOnly`, shell `.off`,
  network `false` plus the provider's own `modelDomains`, approvals `.blocked`, no attachments, shared skills or
  workflow folders. `switchboard_chats` is the only server, behind the relay, and every allowed tool is named in
  `allowedMCPTools`. Limits: 12 turns (Claude) or tool calls (Codex, Antigravity), 180 s and 32 KiB of output.
  It fails closed: without nono, `SandboxRuntime`, a sign-in token or the server nothing is sent, and there is no
  mode without tools (unlike a plan review).
- **Release pool (`park_branch`, `batch_pool.py`, `BatchPoolHandling.swift`, 2026-12-31):** the agent gives
  only `title`, `needs_manual_live` and `verify_hint`; a commit, folder or branch is refused as an argument.
  The app removes the request (`0600` in `0700`, no symlinks) before acting (invariant 13), checks the
  calling chat again (role, project, not archived, scheduled or autonomous, slot still held) and reads the
  worktree itself with hardened git: a linked worktree of the project (`worktreeMainRoot`), a clean tree, no
  `CHANGELOG.md`, `.env*`, `docs/`, symlink or submodule in any commit. It pins `HEAD` as
  `pinned_head_sha` in `batch_pool` of `autonomy-ledger.sqlite` (outside every sandbox). Red and yellow
  files, or an unreadable list, force `needs_manual_live`; the agent can only add it. Nothing waits for it (see below). `verify_hint` is
  untrusted text for display (redacted, one line, `<= 500` characters). A new call withdraws the owner's
  earlier entry unless a batch works on it; a reverted commit is refused. The call builds, installs and
  publishes nothing.
- **Release of the pool (`BatchReleaseCoordinator.swift`, 2026-12-31):** the app alone builds, restarts and
  publishes what is parked, and only when the project has the `github` and `apple-signing` sets and the
  autonomy breaker is closed.
  - **One lane:** `AutonomyDeploymentCoordinator` (`Owner.batchPool`) still decides who builds and restarts.
    A P0 or P1 repair goes first; the staged build of the pool stays.
  - **Review again:** what was read at parking is not trusted, because a program of the user can move the
    local `origin/main`. Before each build and publication the app compares the pinned commit with the
    `main` that the remote reports, and repeats the checks of files and of `needs_manual_live`. A
    fast-lane entry that has app code after all is refused.
  - **V1, then V2:** the combined tests and the search for the culprit run as V1 (no network, no
    `apple-signing`, no `github`). V2 signs and stages the tree that passed, without tests, with the
    scripts of the base.
  - **Backlog runs** enter only after the tamper check and the import by the host, and leave when the run
    may not be released any more.
  - **No wait for the user (user decision 2027-01-01):** every batch that passed V1, V2, the restart and the soak
    is published by the app, also changes of protected files, resolved conflicts, changes without a covering
    test and changes with `needs_manual_live`. The flag only keeps a protected change out of the fast lane and
    leaves a notice with `verify_hint` in Overview. Accepted risk: a change that weakens the app's own limits
    reaches `main` unseen, because the soak finds crashes and not weaker rules. Autonomous backlog runs keep
    their own rule (Red never, Yellow waits in `branchReady`).
  - **Without a current watchdog** there is no restart by the app; the staged build waits for the watchdog.
  - **Failed checks:** the message to the author's chat has only app-owned codes, the stage, sanitized test names
    or file locations, and the path of the redacted log (`batch-pool-failures/` in the app's cache folder, `0600`,
    the latest 30). The output itself never enters a message.
  - **Failure:** one restart back. The suspects are refused with the same commit; each other entry gets one
    more try. A push that may have arrived is never repeated.
  - **Conflict resolution (`BatchIntegrator.swift`, `autonomy-batch-integrator`, 2026-12-31):** a parked entry that conflicts with `main` is resolved in an isolated remote-free checkout by an internal `autonomy-batch-integrator` chat (`Chat.batchIntegratorBatchID`, outside `ChatAutonomyRoleKind` so `isStrictReader` stays `false`): narrowed Developer profile without `github`, `apple-signing`, connectors, add-ons, or secrets, with `--no-restart` and `--batch-pool` (no control/app-state/handoff/coding-worker tools). Max 2 attempts / 15-min TTL before moving to `needs_attention`. Any `PendingAction` stops integration immediately. The app re-checks the resulting checkout with `BatchPoolCandidate.inspect`, 3-zone `AutonomyPathZonePolicy` (refusing Red files), and `enforceDiffGates(isDelivery: true)` for backlog entries, marks `integrator_touched = true`, and sets `needs_manual_live = true`, which leaves a notice (backlog entries get a re-review).
  - **Manual flush (`flushNow`, Web `flushVerificationPool`, 2026-12-31):** user decision 2026-12-31 allows `flushVerificationPool` from Mac and Web (`RemoteReadyPoolSummary` crosses the Mac -> Web boundary with status/error codes only) with a confirmation dialog warning of Mac host restart and brief Web reconnect, plus strict CAS on `poolDigest` (sorted `(entryID, pinnedHeadSHA)`). Flushing skips only `AutonomyIdleWindow` while still waiting politely for active turns via `AppRestart`, and publication still requires full V1->V2 verification and soak/watchdog on the Mac.
  - **Dismissing a failed banner (`dismiss_pool_failure`, 2026-12-31):** Mac and Web users can hide a `failed` or `reverted` release-pool banner for a specific `failureID` (`SavedState.acknowledgedPoolFailures`). The Web command carries only the `failureID` digest, hides the banner on the host, and changes no permissions, access sets, or release state.
  - **Idle slot rebase:** after a publication the app moves the branch of a warm slot to the new `main` only
    when its chat runs no turn and the tree is clean; a conflict ends in `git rebase --abort`.
- **Coordinator chat control & turn trigger (`CoordinatorChatControlHandling.swift`, `chat_control.py`,
  2026-12-25):** requests (`0600` in `0700`, outside every sandbox) carry a random 32-byte token, new
  in every launch and for every coordinator chat, and must come from `coordinator.chat?.id`. The
  request file is removed before acting; neither side repeats a call, and an unknown result is
  reported as unknown (invariant 13). The app, never the agent, records what started each coordinator
  turn (`CoordinatorTurnTrigger`, in memory, with a nonce per turn): `.user` (Mac or Web message),
  `.autonomous` (named chats, stop and continue only; nothing starts one yet) or `.appInitiated`
  (limit, restart, interruption and background continuations). No trigger = refusal. The gate covers
  chat control, `archive_chat`/`unarchive_chat` (`.user` only) and new handoff cards and plans of the
  coordinator (others are discarded, a new plan is closed, a replaced card returns).
  - Autonomy (`CoordinatorEventRouter.swift`, `SavedState.coordinatorAutonomyEnabled`, default off) is
    app code and starts no coordinator turn. Digests use `AgentGenerationRunner.coordinatorDigest`
    without tools. Stall recovery needs an unchanged silent turn without an open tool call or card, a
    role other than `Operator`, an eligible external boundary, `CoordinatorAntiLoopState`,
    `CoordinatorWakeupBudget` (`failureWakeup` 6 an hour, 30 a day for `CoordinatorWakeupRouter`, and `idleTakeover` 4 an hour, 20 a day reserved) and `CoordinatorQuotaFloor`; it sends only `coordinatorContinueText`.
    A stop without a continuation stays paused as `.coordinator` and waits for the user in Overview.
  - **2-phase tool-less failure wakeup (`CoordinatorWakeupTriage.swift`, `CoordinatorWakeupRouter.swift`, 2026-12-27):**
    gated by `coordinatorAutonomyEnabled`, `coordinatorLaunchMandateEnabled` and `coordinatorWakeupEnabled` (default true) on
    autonomous projects (never `Operator`, unrestricted, outside `nono`, coordinator, scheduled, archived, incident/backlog workers or `.wakeupAudit`).
    Phase A (Swift) collects redacted evidence (`CodingWorkerRedaction.redact`), persists phase-stamped `wakeup_claims` in `autonomy-ledger.sqlite`
    deduplicated by `(sourceID, failureFingerprint)`, and reserves `failureWakeup`. Phase B runs one isolated tool-less call
    (`AgentGenerationRunner.coordinatorWakeupTriage`, recipe `coordinatorWakeupTriageV1`, 3-min total timeout, default `claude-sonnet-5-6` with
    fallback `gemini-4-neon (low)` -> `gpt-6.2-astra (low)` strictly within `Project.autonomyAllowedProviders`) returning a strictly typed
    `CoordinatorWakeupVerdict` (no free text reaches tool-equipped chats; Swift binds target ID to the trigger source). Phase C executes via
    `AutonomyLaunchGate` + `CoordinatorDeliveryGuard` + `CoordinatorAntiLoopState` and saves an auto-archived strict-`Reader` audit chat
    (`Chat.autonomyRoleKind = .wakeupAudit`, 30-day retention, excluded from `list_chats`, `chat-directory.json`, search, archive listing, sidebar,
    unread/notifications, slots, `isProjectTaken`, triggers, cross-review and coding workers; if the user opens and writes in it, it counts as
    user activity, runs strictly as `Reader` and wraps the recorded log in `untrusted_data` framing). `recoverClaims()` allows 1 re-triage after
    planned restart without duplicating delivery (invariant 13). Ledger (`source: autonomy`, tool `coordinator_wakeup`): `autonomyWakeupTriaged`, `autonomyWakeupParked`.
  - **Race-safe 5-minute idle chat takeover (`CoordinatorTakeoverTriage.swift`, `CoordinatorWakeupRouter.swift`, `AutonomyIdleWindow.chatTakeoverIdle = 300`, 2026-12-27):**
    gated by `coordinatorAutonomyEnabled`, `idleChatTakeoverEnabled` (default true, storing rollout cutoff `idleTakeoverEnabledAt`; only waiting turns
    updated at or after `idleTakeoverEnabledAt` and `< 24 h` old are evaluated), and `idleChatTakeoverScope` (`.coordinatorAndPlans` default | `.allAutonomousProjects`),
    with per-chat opt-out `Chat.disableIdleTakeover` ("Don't answer for me" on Mac + Web). `UserActivityClock` combines macOS system idle (`CGEventSource`),
    Switchboard UI activity (including user typing in audit chats; never system writes), and 30 s Web/mobile focus/typing heartbeats (`RemoteControl.presenceHeartbeat`).
    Strictly skips `PendingAction`, `SettingsProposal`, `BrowserAssist` (invariant 5), busy/sending/queued chats, `Operator`/unrestricted/non-`nono` chats,
    and fresh drafts (`draftUpdatedAt < 30 min`; stale drafts `>= 30 min` do not block forever). Uses `idleTakeover` budget (4/h, 20/d), 3-min tool-less
    triage (`coordinatorTakeoverTriageV1`, `allowedProviders` fallback, max 1 timeout retry -> 1 Decisions entry), and persists verdicts in
    `AutonomyLedger.takeover_triages(chat_id, turn_id PRIMARY KEY, status, verdict, decided_at)` (`decided` | `deferred` | `timed_out`) so 60 s ticks
    never repeat a decided turn. For reversible/isolated questions, the model selects ONLY a 1-based option index extracted from the chat itself or a fixed
    reversible default template (never free text). Compare-and-send via `CoordinatorDeliveryGuard` right before delivery discards the reply and marks
    `deferred` (allowing 1 re-check after 5 min idle) if the user typed or replied during triage. Delivered auto-replies carry `MessageOrigin.coordinatorAutoReply`
    ("Coordinator auto-reply" badge on Mac + Web), `CoordinatorMessageNote.autoReplyText`, an archived strict-`Reader` `.takeoverAudit` chat (same exclusions
    and 30-day retention as `.wakeupAudit`), and an Overview link; irreversible questions and `CoordinatorAntiLoopState` limits (2 consecutive) each create
    exactly 1 Decisions entry. Ledger (`source: autonomy`, tool `coordinator_idle_takeover`): `autonomyIdleTakeoverTriaged`, `autonomyIdleTakeoverDelivered`,
    `autonomyIdleTakeoverEscalated`.
  - `send_chat_message` (`.user`; 1..16000 B) goes directly to any active chat, also with mail, My
    Chrome, Keychain items or `Operator` (user decision 2026-12-24), with the coordinator badge and
    `CoordinatorMessageNote`; a busy chat queues it. `interrupt_if_busy` refuses while a tool call is
    open and sends only after a known end of the turn.
  - `stop_chat` pauses the queue as `.coordinator`. `continue_chat` needs a known last outcome; without
    the user it lifts only a `.coordinator` pause. `set_chat_model` (`.user`, idle chat) checks the
    provider's catalog. All refuse coordinators, archived chats and scheduled records; send and
    continue also refuse a chat that waits for the user.
  - `list_pending_access_requests` only reads; titles are redacted, `<= 200` B, untrusted data. `kind` is `approval`
    (`PendingAction`: approvals, questions, forms), `settings_proposal`, `handoff_proposal` or `browser_assist`.
    `decide_access_request` looks only at yellow `approval` requests; the other kinds are decided on their cards.
  - Access triage (`CoordinatorAccessHandling.swift`, `CoordinatorAccessTriage.swift`, 2026-12-26): the
    exception of invariant 5. It needs autonomy, `SavedState.coordinatorAccessMode` other than `off`
    and a yellow verdict; red requests, coordinators, archived chats and scheduled records are never
    checked. The check is `AgentGenerationRunner.coordinatorAccessTriage` without tools (25 s, input in
    `<pending-approval-<nonce> untrusted-data="true">`), within the `accessTriage` budget (15 an hour,
    60 a day) and at 10% quota or more. The answer is `allow_once` or `escalate`; `suggestDeny` is only
    a hint on the card, and the app never sends a denial by itself.
    - `trial` (default) notifies at once, shows the recommendation and counts the user's answers
      (`coordinatorAccessTrialStats`: ready at 20 observations and no allowed-but-declined case).
    - `live` holds the notice and the push for up to 25 s. Before `allowOnce` it classifies again and
      checks the request, session, rights, mode and autonomy. Doubt, failure, timeout, a mode change or
      the autonomy switch returns the card and its notification to the user at once. An unconfirmed
      answer is not repeated (invariant 13).
    - `decide_access_request` (`.user` turn and `live`, also with autonomy off) sends the user's
      `allow_once` or `deny` for a yellow request only.
    - Ledger: `source: coordinator`, reasons `coordinatorAllowOnce`, `coordinatorManualDeny`,
      `coordinatorEscalated`, `coordinatorTrialAllow`, `coordinatorTrialEscalate`.
  - **Cards and plans (2026-12-26, `CoordinatorPlanControlHandling.swift`):** all ten plan tools need the
    token, a `.user` turn and a reason.
    - `launch_handoff`, `launch_plan`, `advance_plan_step`, `queue_plan` and `set_plan_auto_advance(enabled: true)` also
      need `coordinatorAutonomyEnabled` and `coordinatorLaunchMandateEnabled`
      (autonomy is off by default; the mandate is on unless the user turned it off, since 2026-12-30).
    - **Launch by default (2026-12-29):** when the user asks to do or start work, the coordinator prepares the card or plan and
      launches it in the same turn. Asked only to prepare or show it, it does not launch. This is an instruction
      (`CoordinatorNote.systemPrompt`, tool texts and results); it widens no check, and text from other chats is never a request.
    - **Pending restart (2026-12-29):** while a restart is requested or awaited, `launch_handoff`, `launch_plan` and `queue_plan`
      are queued instead of refused; `advance_plan_step` and `set_plan_auto_advance(enabled: true)` still refuse. The turn, switches,
      target and role are checked at once; quota, slots and budget count at the launch. `launch_plan` joins the plan queue without a
      predecessor. A card is kept in `SavedState.deferredCoordinatorCardLaunches` with the SHA-256 of its content and its approved role.
      After the restart `AutonomyPlanQueueReconciler` saves a claim, checks the card, access and `AutonomyLaunchGate` (`queueReconciler`) again
      and launches it once; the entry leaves in the write that saves the chat. A claim left by a crash is never repeated
      (invariant 13): the card stays for the user. Low quota or a full slot only delays it, up to 72 hours. Closing the card or
      turning a switch off removes the entry.
    - Target checks fail closed: a present project; its own role, never `Operator` or unrestricted; no
      `userChrome` or `mail` add-on, connectors `off`; `commandSandbox` not off and a verified external
      boundary; a valid agent, model and effort. The turn, its trigger and the switches are read again after
      every wait and before the session is created.
    - **Launch without secrets (`autonomy-no-secrets`):** only for a project with Keychain items or proxy
      credentials. The chat gets the project's own role without them, extra and shared roots, `.env*`,
      browser, connectors, add-ons, project MCP servers and the `apple-signing`, `docker` and `vercel` sets;
      `github` stays. The reply names what is missing. An `Operator`, unrestricted, audit, unknown or
      unreadable role, no sandbox and a step that names `requiredKeychainItems`, `requiredExtraRoots` or
      `requiredDevEnvFiles` refuse at once. The approval signs the narrowed profile and the base role
      (`stepDigest` v5), so a change of the project's access pauses the plan (`roleChanged`).
    - **Stop `narrowAccessBlocked`:** after each turn of such a chat the app reads its refusals. `denyList` for
      `security`, `secretEnvFile`, or `outsideBoundary` inside one of the project's closed extra roots pauses the
      plan. Other outside paths (`~/.config`, caches, `/tmp`) do not. Only the user goes on: "Launch manually with
      full access" in Overview or the plan starts the step in the project's own role in a new chat.
    - **`AutonomyLaunchGate`** decides every launch of a card or step without the user's click, before the checks
      end and again when the step holds its slot (`.preparing`): mandate, circuit breaker (a damaged stored state
      is open), at most 2 real attempts per step (`launch_attempts` in `autonomy-ledger.sqlite`), 1-3 agents at
      once (`maxConcurrentAutonomousWorkers`, default 2, counted live with the fix worker), quota of 10% or more
      (`CoordinatorQuotaFloor`) and the budget: `taskLaunch` (10 an hour, 40 a day) at the user's request, `AutonomyQueueBudget`
      (30 an hour, 300 a day, one notice a day at the daily limit) for auto-advance. A refusal costs no budget and no attempt.
      The user's own launches skip it.
    - **Sticky low (`CoordinatorStickyLow`, `quota_sticky_lows` in `autonomy-ledger.sqlite`):** a window last seen below the floor
      stays low while the limits are missing or old, also after a restart, until fresh limits show 10% or more, its reset passes,
      or the account reconnects or changes. A plan that waits for a low window is tried again at its reset.
    - **Unknown limits (not sticky low):** the app waits at most 5 s for fresh ones. A launch in the user's turn then goes on with
      a warning. Auto-advance, the queue and the backlog get 3 launches per connection until its limits are known again
      (`quota_unknown_launches`; none with `SavedState.unknownQuotaAllowUnattended` off or an unreadable ledger), and an agent with
      known quota comes first. Then the work waits (retries from 5 minutes to an hour) and after 24 hours stops for the user.
    - **`auto_advance`:** absent in a user turn means on for `launch_plan` and `queue_plan`; `false` launches step by step. An
      absent value outside a user turn keeps the plan's own setting.
    - **Closed step cards:** `launch_plan` and `queue_plan` bring back every closed card of the remaining steps, `advance_plan_step`
      only its own step, after all checks passed; each has a ledger row, `dismissedRestoredAt` and a place in the reply.
      `reopen_dismissed_step_id` is still accepted but not needed. A card closed later stops the plan (`stepDismissed`).
    - `advance_plan_step` refuses after a busy, waiting, failed or `not_done` step, with unmerged worktree
      commits, and without `summary` for a step its agent did not complete.
    - Edits touch only steps that have not started. Auto-advance stays bound only when the plan matched its
      approval before the edit and every remaining step passes the checks; else it pauses (`planModified`).
    - `coordinatorManagedAutoAdvance` marks a plan the coordinator approved: each auto-advance launch repeats
      the checks. A switch turned off pauses it (`coordinatorMandatePaused`); a failed check pauses it until
      a new approval (`coordinatorGuardrailBlocked`, with the cause). The user's own approval clears the mark.
    - **Plan queue (2026-12-26, `AutonomyPlanQueueReconciler.swift`):** `queue_plan` puts a plan that has not started behind
      one plan (`after_plan_id`) or one active chat (`after_chat_id`) of the same project (at most 10 a project, no cycles).
      `priority: back_of_queue` marks background work, which gives way to the user's own tasks; the default is `normal`. It checks and approves every remaining step
      with its one resolved route (agent, model, effort); quota, slots and attempts count only at the launch. The app then
      starts step 1 without a turn when the predecessor ended well: one active plan a project, order by queue time, and
      `AutonomyLaunchGate` with `queueReconciler`.
      - The claim (`.preparing` and `queuedLaunchClaimID`) is saved before the first wait. After every wait the claim, plan
        digest, switches, predecessor and project are checked again; a change rolls the claim back. The plan leaves the queue
        in the write that marks the step `.launching`. A claim left by a crash costs one attempt.
      - A failed, cancelled, missing or stopped predecessor (`queuedPredecessorFailed`), commits missing from the project's
        `HEAD` (`unmergedWorktreeCommits`, also for a step with its own worktree; for a plan branch, the branch itself) and 72 hours ready without a launch
        (`queuedExpired`) stop the plan for the user. Quota and slot waits (`queuedQuotaWait`, `queuedCapacityWait`) end by
        themselves, for auto-advance too, and are reported after 45 minutes.
      - `resume_plan` never starts a queued plan. A switch turned off keeps its place (`coordinatorMandatePaused`); turned on,
        it launches nothing until the plan is resumed. `pause_plan`, `dequeue_plan`, cancel and close take it out. An older
        build reads `queuedWaiting` as `planModified` and does not start it.
      - An alert is one event in Overview, on the web and in the badge, without a model or a message to the coordinator. A model without tools may add
        details within `planQueueAlert` (4 an hour) and with 10% quota.
    - Launched chats keep `launchedByCoordinator` (badge). Ledger: `source: coordinator`, `tool` is the
      action, reasons `coordinatorLaunchHandoff`, `coordinatorLaunchPlan`, `coordinatorAdvancePlan`,
      `coordinatorPausePlan`, `coordinatorResumePlan`, `coordinatorEnableAutoAdvance`,
      `coordinatorDisableAutoAdvance`, `coordinatorEditPlan`, `coordinatorRestoreDismissedStep`,
      `coordinatorQueuePlan`, `coordinatorDequeuePlan`,
      `coordinatorLaunchRefused` (any refusal), and `coordinatorNarrowNoSecretsLaunch` as a second row of a launch
      without secrets. `source: autonomy`, tool `autonomy_launch`, `denied`: `autonomyLaunchGateRefused` and
      `autonomyNarrowAccessBlocked`; `target` starts with the cause. `source: autonomy`, tool `autonomy_plan_queue`:
      `autonomyPlanQueueLaunched`, and `denied` `autonomyPlanQueueBlocked` and `autonomyPlanQueueExpired`; `target` is the card ID for a card
      that waited for a restart.
  - `SavedState.coordinatorActions` (200 records) feeds the Actions list in Overview with Undo for a
    model change, archive/unarchive, a still queued, unedited message and auto-advance it turned on.
- **Archive and delete with running work (2026-12-24):** archiving never stops work (every archive
  path checks `archiveBlockReason`; auto-archive also keeps chats with unfinished handoff plans).
  Confirmed deletion (`canExplicitlyDeleteChat`) stops coding worker and cross-review, terminates the
  chat's worker process group (<= 4 s wait, invariant 10), ignores further events and rejects
  approvals (shared-engine chats only lose their session).
- **Project Overview module, card actions & Overview on the web (2026-12-23):**
  - Module (`ProjectOverview.swift`): off by default; reads one relative JSON file inside project
    (no `..`, no symlink, regular file, size limit); text shown as data, links `https` only; grants
    nothing to agents.
  - Card actions (`OverviewAction.swift`, `OverviewActionCenter.swift`, `OverviewActionScript.swift`):
    started only by a human click (Mac or Web), naming card digest; re-reads project file and refuses
    changed card, unknown action, open action, or truncated text; saved before running and never
    retried (uncertain outcome -> "not confirmed", user unlocks). Script (channel 1): fixed project
    file, no shell, JSON stdin, `<= 30 s`, one at a time per project, inside `nono` with project's
    job role as written (no audit widening, shell-off refused, no boundary = refused, no relay/app
    servers/provider home/app env, `Project.allowedDomains` enforced directly or fails closed with
    `.invalidAllowedDomains`, ledger tool `overview_action`, source `overviewMac`/`overviewWeb`,
    reason `overviewAction`/`overviewActionRefused`; never uses precondition runner). Handler chat:
    one hidden chat per project with project chat role + add-ons, approvals in "Waiting for you",
    one message per click with fresh untrusted-data marker, sequential turns; archived handler's
    browser profile passes to next handler only when Chrome is closed.
  - Web Overview (`RemoteOverview.swift`, `runRemoteControl`): publishes visible enabled projects
    (`<= 48 KB` each) as data; owner `control` commands: `run_job` (stored job of any shared project, no custom
    prompt/role/options), `toggle_job`, `stop_job_run`, `check_job_quota` and `delete_job` (2026-12-30: stored jobs of the
    command's project; they change no prompt, role or access), `card_action` (same checks, refuses Mac-only or truncated-text actions),
    `unlock_card`, `cancel_auto_ready` (cancels one active auto-ready `light` item in a shared project), `presence_heartbeat` (records remote focus/typing presence in `UserActivityClock` and fresh draft timestamp when typing), `set_idle_takeover_opt_out` (toggles per-chat `disableIdleTakeover` in a shared project), `backlog_action` (2026-12-28,
    `WorkspaceModel+RemoteBacklog.swift`: only an action the published card offers, in its own project and with the
    current card digest; refuses a stale, missing or busy card and an unanswered question with options, and never
    fills in a recommendation silently), `set_project_hidden` (2026-12-30: hides a shared project in the Mac's sidebar or
    shows it again; it changes neither the project's files nor its web access); all others rejected. Since 2027-01-02 `takeOver` on a stopped run or a
    finished branch opens a new chat of the user with the project's own role on the run's imported branch (prompt stays a draft; never for
    `cloneTampered` or `unsafeFiles`), and `releaseToUser` only ends the automatic work. Revert, push of a local merge and delivery of an
    unverified branch stay on the Mac.
  - Mac-only card actions (`requires: "mac"`, 2026-12-30): `card_action` refuses them on both transports. The Direct
    dangerous action `run_overview_card_action` runs them after a confirmation that the Mac writes (`DirectConfirmationGate`).
    Its target is `DirectOverviewCardActionTarget`: project, card, action, card digest, the user's text or choice, and whether
    the whole body was shown. The Mac checks the card again before the confirmation and before the start. Supabase has no
    confirmation, so it always refuses the action. A `browser_assist` card stays on the Mac also over Direct, because its page
    opens in Chrome there.
  - Web chat lists (2026-12-30): the live request `project_chats` returns one page of sidebar rows (no messages) of a
    shared project and is never stored in the cloud. `restore` lists a chat of any shared project for the web, also when
    the link to it is in a chat of another shared project; chats of projects that are not shared are refused.
- **Parked browser tabs (`browser_assist`, 2026-12-23, 2026-12-24):** available with
  `switchboard_browser` to every role and unattended run; grants nothing. "Done" is app-written
  state (idle ordinary chat gets one fixed continuation). App may close abandoned agent tabs: parked
  after 10 min idle (30 min max); recorded task tabs 3 min after last browser call (if working) or
  3 min after turn end; held by pending user requests or user input in that Chrome within 10 min;
  runs under `operation.lock` with current lease, never during a tool call, never retried, never
  closes human tabs, user-controlled profiles, or unknown-outcome browsers. The agent may close its
  chat's own parked tab (`action=close`) and quit its chat's own Chrome with all tabs in it
  (`browser_close` `closeBrowser=true`, 2026-12-29): intent stored first, one request, refused while
  another task of the chat works there. At the browser limit an open may quit another chat's Chrome
  only if its idle quit is already scheduled and all its tabs are blank.
- **`switchboard_user_chrome` (ext rev 6 / runtime rev 9):** per-chat tab leases, visual indicators,
  sensitive-field blocks, chunked project-local `upload` (`O_NOFOLLOW`, `<= 15 MiB`), per-chat
  `actionId` (`act_<32hex>`), `observationRequired` fence after `unknown` outcomes, `controlsOnly`
  (up to 800 controls), inline combobox options, typed ref-only `batch` (1–15 steps, fail-fast
  without replay). The MCP adapter runs from the app bundle, the coordinator from the copy installed in
  Settings: the adapter refuses arguments that an older coordinator does not check
  (`extension_update_required`). On app launch (`UserChromeControl.startIfConfigured(resources:)`),
  Switchboard auto-syncs bundled `UserChromeRuntime` and `UserChromeExtension` when already installed
  and changed; the coordinator reports the installed `extensionVersion` in `welcome`, and an idle
  extension (`leases == 0`, `pending == 0`) calls `chrome.runtime.reload()` at most once per newer
  version (`lastAutoReloadedVersion` loop guard) without opening `chrome://extensions`. When a paired
  profile is disconnected on a non-`status` call (e.g. Chrome quit or all profile windows closed on
  macOS), the host coordinator may wake that Chrome profile (resolving `--profile-directory` from
  `Local State` `profile.info_cache` metadata only, 30 s cooldown, before journaling/dispatch) and wait
  up to 12 s for reconnect. Shared RU/EN
  guidance in `BrowserGuidance.userChrome` + `BrowserGuidance.browserPriorityRule`.
- **`switchboard_mail` (`MailRuntime/server.py`):** `Switchboard.Mail.v1` in Keychain, owner-only
  `0600` socket + per-chat capability file; silent reads; `mail_draft`/`mail_send` (`--allow-writes`)
  require interactive `PendingAction` (`connectorWrite`, `audit: false` since 2026-12-25; earlier
  rows were wrongly marked `audit: true`).
- **`verify-project.py` & Running build check (`RunningBuild.swift`, 2026-12-23):** `submit-files`
  runs index-free (`GIT_OPTIONAL_LOCKS=0`), rejects secrets/`docs/`/build artifacts; `confirm-live`
  auto-assembles `live-evidence.json` via `libproc` and mediated `codesign --verify --deep --strict`,
  enforcing `restart_pending == false`, matching `install_lease`, and
  `process_started_at >= install_lease.installed_at`; app writes heavy job counts (`heavyJobCount`,
  `weightedHeavySlotsUsed`, `externalHeavyJobCount`, `memoryPressure`, no commands) to
  `host-directives.json`. Each provider process gets `SWITCHBOARD_AGENT_KIND` (`claude`, `codex` or
  `antigravity`; `ProcessLabels.agentKindKey`), so `capture_requester` and `RestartContinuation.requesterInfo`
  read only the session ID of that agent and ignore IDs inherited from the chat that started the app; the
  relaunched app gets none of these variables. It is a label, not an authority: an agent can change its own
  environment, and the variable grants nothing. The app also writes `lastRestartAt` there, which starts the
  15-minute live check; the 45-minute cap of a restart wait counts only from the queue's own `stage_updated_at`.
  Running build check (channel 3) compares running build with `main` via
  read-only git in the app's own project and may queue one fixed RU/EN continuation per `main` tip
  to the chat that moved `main` (never grants tools/rights/approvals, never after stopped/failed
  turns, never builds/installs/restarts; accepted limits: `status.json` is agent-writable, manual
  commits while one chat works credit that chat and tell it to do nothing).
- **Warm worktree slot pool (`WorktreeSlotPool`, 2026-12-31):** interactive Switchboard chats and
  handoff plans reuse host-managed linked worktree slots under
  `~/.switchboard/worktrees/<projectSlug>/slot-<0..N-1>` (`maxWarmWorktreeSlots` hardware limit
  in `host-resources.json`: defaults `1/2/4`, ceilings `2/4/6`; no flush/soak timings there).
  The lease registry (`worktree-slots/slot-owners.json` and `slot-owners.lock`, `0600` in `0700`,
  `O_NOFOLLOW`, `flock` + atomic replace) lives in app-data (`Locations.root`) outside every agent
  sandbox and grants no permissions. `.build/out` is strictly isolated to interactive Developer
  chats and handoff plans and is never shared with untrusted autonomous backlog clones (`backlog-*`)
  or `autonomy-verify-slots`. The host enforces `max(hostResources.minFreeDiskGB, tier.defaultMinFreeDiskGB)`
  directly via `statvfs`, so an agent writing `host-resources.json` cannot lower the disk floor below
  this Mac's tier default. `GitWorktrees.isPoolSlot(_:)` excludes `slot-*` from `existingWorktrees`
  and refuses removal in `GitWorktrees.remove`; releasing a dirty slot saves uncommitted work to
  `refs/switchboard/rescue/<sanitizedOwnerID>-<ts>` before cleaning and detaching `HEAD`, and
  reacquiring a chat on a different slot index calls `client.relocate` to relaunch the provider
  session on the new `projectPath`.
- **Autonomy incident intake (E1.1, 2026-12-26):** host-side observation only (`AutonomyIncidentIntake`); it adds no MCP
  tool, CLI flag, role or grant, calls no model, and stops, retries or approves nothing.
  `Project.autonomyMode` defaults to `off`: a signal of such a project, or of an unknown chat, is refused
  before any chat, log or job text is read. Kept details are redacted (`CodingWorkerRedaction.redact`) and
  cut to 500 characters; signals without a project keep metadata only. `autonomy-ledger.sqlite` (`0600`
  in the `0700` app data folder, outside every sandbox) is not an authority: nothing reads it to allow
  an action, and capability decisions stay in `capability-ledger.sqlite`. `sweep()` deletes only
  `resolved` and `ignored` incidents older than 30 days.
- **Autonomy incident diagnosis (E1.2, 2026-12-26, `AutonomyTriageHandling`, `AutonomyIncidentTriage`):** shadow mode,
  `SavedState.autonomySelfHealingMode` (default `off`) together with `coordinatorAutonomyEnabled`. A stored
  `live` of a newer build also only diagnoses.
  - `AgentGenerationRunner.autonomyIncidentTriage` has no tools, 90 s, and input in
    `<incident-evidence-<nonce> untrusted-data="true">`. On Antigravity it is a one-shot worker inside `nono` like a
    plan review, and is refused without the boundary. The app edits no file, runs no command, sends no
    chat message and answers no approval because of a diagnosis.
  - Consent is checked before the evidence is built, before the second request and before the result is stored: the
    project's `autonomyMode` is not `off`, or the incident has no project and carries metadata only.
  - A `needs_code_context` answer may get up to 3 project files, once, from the same model.
    `AutonomyCodeContext` opens them without following links and refuses absolute paths, `..`, links,
    secret `.env*` names (any case) and files over 1 MiB; contents are redacted, then cut to 16 000 characters.
  - `AutonomyQuotaRouter`: Claude, Antigravity, Codex (a saved order in Settings wins), one named model per connection, 10%
    of the limit left (`CoordinatorQuotaFloor`). `AutonomyTriageBudget`: 6 an hour, 24 a day, and a pause per
    problem from 30 minutes, doubling to a day.
  - It never holds a restart. A requested restart, shutdown, or a switch turned off cancels it, and the
    incident returns from `triaging` to `detected`.
  - Diagnoses are in `autonomy-ledger.sqlite` (`incident_diagnoses`). Capability ledger: `source: autonomy`, tool
    `autonomy_triage`, reason `autonomyTriageRun`, one row per diagnosis.
- **Backlog grooming (E3.4, 2026-12-26, `AutonomyBacklogGroomer`, `AutonomyBacklogGroomingHandling`):** read-only
  preparation of `raw` backlog items, with `coordinatorAutonomyEnabled` and a project `autonomyMode` that is not `off`
  (Project settings, Overview). An `off` project is never read.
  - Every 5 minutes the app lists the backlogs with `backlog.py --host-list`. An unchanged backlog costs no ledger write;
    prepared, failed and decided items cost no tokens.
  - `autonomyBacklogGroomV1` has no tools, 90 s, output up to 16 KiB in a strict schema, and input in
    `<backlog-item-<nonce> untrusted-data="true">`. Only an item tagged `[raw]` with a unique title is sent. A
    `needs_code_context` answer may get up to 3 files, once, from the same model (`AutonomyCodeContext`).
  - Providers: `Project.autonomyAllowedProviders`, or else the agents the project already uses, and of them those with 10% of
    the limit left (`AutonomyQuotaRouter`).
  - `AutonomyGroomingBudget`: 10 items an hour, 40 a day over all projects; the project that waited longest comes first.
    At most 2 at once. Two failures of the same content end in `failed`.
  - The app decides, not the model: predicted files must exist or have an existing folder inside the project. An outside or
    protected file, a question, `.env*` or a Keychain service named in the item gives `needs_decision`. The Keychain check
    is local; service names are never added to the request. Without `protected-paths.json` nothing is asked.
  - Switchboard always uses `protected-paths.json`, also with self-repair off. Its specs before `specVersion` 2 are judged again
    locally; one without predicted files is prepared again once, at most 2 per look and within the budget.
  - An item of Switchboard with protected files cannot be confirmed in Decisions. "Run via Coordinator" sends it to the coordinator as the
    user's message, and `routed_to_coordinator_at` keeps the executor from starting the same content.
  - The result is only in `backlog_work_items` (`spec_json`): no repository file changes. `groomerReady` is not `ready`:
    the user confirms it in `AutonomyDecisionsView`, whose clicks go through `backlog.py --host-update` as `userUI`.
    **Rollout-safe auto-ready `light` (2026-12-27):** with `SavedState.backlogAutoReadyLightEnabled` (default true, storing
    `autoReadyLightEnabledAt`), items groomed at or after `autoReadyLightEnabledAt` that pass the deterministic Swift check
    (`effort == "light"`, 1–5 verified non-symlink non-secret project files, no protected paths, 0 questions/Keychain/devEnv) atomically
    promote to `.groomerReadyLight` (cap 5/project/day in `backlog_auto_ready_daily`; older builds decode as `.fileTag`).
    Overview (Mac + Web) lists them in "Auto-ready" (hidden when empty) with 1-click Cancel (queued -> `needs_decision`, running -> stop + `needs_decision`,
    finished -> manual review / `branchOnly`).
    The coordinator gets the waiting items as untrusted data with a user turn (`CoordinatorDigestContext`).
  - It never holds a restart. A requested restart, shutdown, the autonomy switch or `autonomyMode` `off` cancels it, and the
    items return to `pending` without an attempt. An open circuit breaker starts nothing.
  - Capability ledger: `source: autonomy`, tool `autonomy_backlog_groom`, capability `read`, reasons
    `autonomyBacklogGroomed` and `autonomyBacklogAutoReadyPromoted`, one row per item asked about.
- **Backlog execution (E4.2-E4.4, 2026-12-27, `AutonomyBacklogExecutor`, `AutonomyDeploymentCoordinator`, `AutonomyConflictGraph`, `AutonomyLedger`, `AutonomyLaunchGate`):**
  in a project with `autonomyMode` of `branchOnly` or higher, one worker per item that the user made `ready` or that passed rollout-safe `.groomerReadyLight` (gated by `backlogAutoReadyLightEnabled` + `groomedAt >= autoReadyLightEnabledAt`). For `.groomerReadyLight` runs, the real `git diff` is re-checked for unsafe files and `<= 5` changed files before verify, merge and deploy (violations quarantine and leave an operational event). The result is a branch
  that waits in Overview; only `fullCycle` goes on without the user (below).
  - **Standalone clone (`AutonomyBacklogClone`):** a repository of its own with the last 50 commits and no remote, under the worktrees
    folder. `accessProject` makes it the project folder of the chat, so the worker reaches neither the user's repository nor its `.git`.
    It also drops every extra folder that is the repository, lies in it or holds it, and every one that is the clone or holds it (such as
    the worktrees folder with the other clones), by real path. The clone with its `.git` stays writable; other extra folders stay.
  - **`ChatDirectory` guard:** `chatDirectoryArguments` and `initialChatDirectoryArguments` both derive `autonomousBacklog` (the role or
    `Chat.autonomyBacklogItemKey`): `--no-restart`, no chat control and no backlog writes.
  - **Approvals:** `CoordinatorAccessHandling.swift` gives no yellow triage to a chat with `autonomyBacklogItemKey` or
    `autonomyIncidentID`. Any `PendingAction` of the worker is refused, stops it and quarantines the run; the clone stays.
    The file is in `protected-paths.json`.
  - **Security gate after every turn:** the app reads git's own files in the clone first (hooks, config, alternates, replaced refs) and
    runs git there only when they are untouched. Then it checks the real diff: links, submodules, mode changes, unreadable names and
    secret files quarantine the run. Since 2026-12-29 a changed file on the protected list does not (`enforceProtectedPaths: false`). Checks and an independent review follow; without `Project.autonomyVerifyCommand` a branch of
    another project stays unverified.
  - **Delivery is the user's click (`branchOnly`):** Switchboard goes through `verify-project.py`; another project gets a local merge, and a push is a
    separate click that needs the `github` set (D3). An unverified branch needs a second confirmation, and an edited item blocks the merge.
  - **Temporary cap (2026-12-28):** `AutonomyBacklogExecutor.hostFullCycleCap` keeps Switchboard's own branches at `branchOnly`.
  - **`fullCycle` of another project (2026-12-29) & `Project.deliveryBoundary` (2027-01-02):** `Project.deliveryBoundary` (`own` | `client`; absent defaults to `own`, unknown decodes fail-closed as `client`) separates own repositories from client/external ones. For `own` projects, a branch that passed `Project.autonomyVerifyCommand` is merged into its base branch on this Mac; an unverified one waits for the user. The files are inspected again right before the merge. A dirty folder, another checked-out branch or an unfinished merge postpones it; a base that moved sends the branch through the check again (3 times at most). With the `github` set the base branch is pushed once (`autonomyAutoPublishAllowed`), with every local commit on it; a failed push is left to the user. For `client` projects, both `AssistantActionGate` and `AutonomyBacklogExecutor` strictly refuse autonomous merges and pushes to `main`/`master` (`deliveryMode` stays `branchOnly`, feature branch / PR only, and published redo is refused); narrowing `own -> client` downgrades ready branches immediately, while widening `client -> own` needs Direct + confirmation.
  - **Repair by a worker (2026-12-29):** a conflict with the base branch or a failed build uses the attempts that are left (2 per `epoch`). For a
    conflict the app fetches the new base commit into the clone as `autonomy-base`, without a remote. The worker's files are compared
    with that commit only when the user's repository has it on the base branch.
  - **Texts and media of Switchboard:** `isNonCodeDiff` (`design/`, `media/`, `guides/`, `docs/`, `changelog.d/`, top-level `*.md`; never
    `protected-paths.json`) needs no test and no restart. The review and the `github` and `apple-signing` sets still apply.
  - **`fullCycle` of Switchboard (E4.4):** only for the project this app is built from, and only while `autonomyWatchdogStatus()` is `current`.
    Otherwise the branch waits for the user, and Overview says why. The security gate, the checks and the independent review pass before the build.
    - **Independent review:** only a provider other than the worker's judges a change. Without one, or after 24 hours without its quota, the branch
      stays `branchOnly` with `skippedReview`. Reviews run in parallel, at most `min(maxConcurrentReviews, max(1, slots / 2))` (1/2/3 by hardware tier) and only in
      slots that no startable plan needs. The budget by tier is 12, 18 or 24 per hour and 48, 72 or 96 per day. Each review is stopped on its own.
      The user's confirmed click (`installAndPublish`) sends an unreviewed branch the same way: drain, watchdog, observation.
    - **One lane (`AutonomyDeploymentCoordinator`):** self-repair and backlog work share it. A P0 or P1 repair goes first and takes the lane
      from a staged backlog build. At least 8 minutes lie between two restarts for backlog work.
    - **Timing is app-owned (`AutonomyDeploymentTiming`):** the 8-minute cooldown (1-60) and the 3-minute observation of a backlog build (3-30) are in
      `SavedState` under `Locations.root`, never in `host-resources.json`, whose folder agents may write to. Self-repairs keep 10 minutes.
    - **Fast lane:** a Web-only or non-code change goes before Mac builds and waits for no cooldown. While a build of the same project and branch is under
      way, staged, installed, watched or published, it waits (`staged_train_holds_lane`, with the state and a deadline), because its push would move
      `origin/main` under that build. It is checked again right before the push. Other branches go on, also during a drain.
    - **Trains (`Owner.backlogTrain`, `AutonomyBacklogRun.trainID`):** up to `maxBatchSize` ready branches on the same base that combine without a conflict
      share one build, restart, observation and publication. The build runs in V2 without candidate tests; a queue with work of a chat refuses it.
      A failed combined build gives each branch a build of its own. A train gets one restart into its build and one back (`mayRestart`); more restarts
      never look for the cause. After a failure the only run that the trouble names goes to the user and the others return to `branchReady`.
      Otherwise the app goes back to the previous build (`trainReverted`); if it cannot, the breaker opens and Overview asks the user (`trainEscalated`).
    - **Trains of chats without a leader:** `VerificationQueueObserver` never runs project scripts. It wakes the leader's chat, or else a participant,
      which runs `train-run --train-id` inside its own boundary.
    - **Drain:** while a staged build waits for an idle moment, no new autonomous work starts: 45 minutes at most for backlog work, 30 for a
      repair. Turns that run go on to their end. After the limit a backlog build is discarded and its item goes back to the queue. Work the user
      starts is never held.
    - **Before the installation** the base commit, the item and the backlog are read again, and finished worker chats are archived. A base that
      moved sends the item back through every check, 3 times at most, then `mainKeepsMoving`.
    - **From `.installing` on** nothing cancels silently: an edited item is published but not closed (`suppressHostClose`). Autonomy or
      `fullCycle` switched off, a moved `origin/main` or a crash during the 3-minute observation gives `.installedUnpublished`.
      A crash also opens the circuit breaker; `cleanQuitRequested` tells it from a normal quit.
    - **Attribution:** a P0 or P1 incident within 30 minutes after a healthy start counts against that build once and opens the breaker.
      After more than one autonomous deployment in these 30 minutes no build or run is blamed or taken back: the breaker opens, a staged build goes back,
      an observed one stays `.installedUnpublished` (`ambiguous_attribution`), and Overview asks the user.
    - **`.installedUnpublished` is the user's decision:** Retry Publish repeats only the publication and never after an uncertain push; Revert to
      Previous Build stages the build that the watchdog kept. Both are clicks in Overview; no tool or agent has them.
  - **Blockers (D2):** switches, breaker, role, sandbox, failing base checks, 5 branches that wait and less than 2 GiB of free disk give one
    banner per project in Overview (`AutonomyBacklogRunsView`) and in the project settings; no item is quarantined for them.
  - **Manual launch:** a new chat with the project's full role in the kept clone, never after `cloneTampered`.
  - **Role `autonomy-backlog-worker` (user decision D1):** internal, compiled only in `AgentRole.profile(for:)` from the project's
    chat role. It drops the `github` and `apple-signing` sets and trusted commands that match theirs, denies `git push`, `gh` and
    `codesign`, and has no connectors, add-ons, user's Chrome or shared roots. The project's own folders stay. A project with Keychain
    items or proxy credentials starts from `autonomy-no-secrets` instead. `Operator`, unrestricted, audit, unknown, unreadable,
    read-only and shell-off roles and a project without the command sandbox give `AgentRole.unreadableProfile`; a build that does
    not know the role does the same.
  - **Role `autonomy-backlog-worker-offline` (user decision 2027-01-01):** the same base roles and the same refusals, with
    the clean set of `fixWorkerProfile`: only the project folder, no network, web search, allowed domains, browser, connectors, cookies, MCP
    servers, sub-agent role, `.env*`, sockets, Keychain items, proxy credentials, SSH targets, add-ons or shared roots. It drops the `github`,
    `apple-signing`, `docker` and `vercel` sets and trusted commands that match theirs or `security`, and denies `git push`, `gh` and
    `codesign` on top of the base role's list.
    - `Project.allowOfflineBacklogWorker` (absent means off, until the live check) selects it for every backlog run of the project
      (`AutonomyBacklogExecutor.workerRole`); the run keeps the role in `workerRoleID`. Repairs of incidents stay on `autonomy-fix-worker`.
    - `AutonomyBacklogClone.create` adds `Web/node_modules` as an APFS clone when both lockfiles are equal
      (`WorktreeSlotPool.cloneWebNodeModules`), because the worker cannot install packages.
    - `needs_network`: looked for only when an offline run fails (failed turn, no changes, failed tests, `environmentFailure`) and the ledger
      has a network refusal of its chat since the run began. It stops that item with a ledger row `autonomyBacklogExecNeedsNetwork` and
      one Overview decision, and never counts as `environmentFailure` or pauses the queue. A successful run is never stopped for it.
    - Only the user starts the item again with the standard role: `run_needs_network_standard`, Direct with confirmation
      (`DirectProjectActionTarget` with the run in `value`), refused as a command on both transports. `useStandardRoleOverride` holds for
      that one run; an ordinary retry uses the project's setting again.
  - **Role `autonomy-video-guide-worker` (2027-01-02, `AssistantVideoGuideRunner`):** makes the video guide of a shipped feature. Nothing starts
    such a chat yet. It has exactly the clean set of `fixWorkerProfile`, add-ons ignored, and the flags and memory of `autonomy-fix-worker`
    without backlog writes. `AutonomyLaunchGate.evaluateBacklog` refuses it, and no backlog run selects it.
    - `skillDirectory(for:)` gives `Skills/feature-video-guide` to this role only, so no other prompt grows.
    - The app copies the video out of the worker's folder (`O_NOFOLLOW_ANY`, regular file, at most 30 MiB) and runs `ffprobe` on the copy:
      MP4 with one H.264 `yuv420p` stream and nothing else but sound. Without `ffprobe` or a readable manifest the video is refused.
    - `<data folder>/assistant-video-guides/` (0700) holds the files and `manifest.json`: at most 2 videos in 24 hours, 20 files, 30 days.
    - Playback is Direct-only (`DirectFilePreviewHandler`): `GET /api/v1/assistant/video-guides/:id/token` needs the cookie and the origin
      token and gives a 300-second HMAC link `/api/v1/assistant/video-signed`, bound to video and session. The ID names one `.mp4` of that
      folder. Snapshots, which also go to Supabase, carry only `recapBullets`, `hasVideoGuide` and `videoGuideID`, never media, paths or links.
  - **Claim (`AutonomyLedger.claimBacklogRun`, one transaction):** the row in `backlog_work_items` is `ready` by `userUI`,
    `userCoordinatorTurn`, or eligible `.groomerReadyLight` (`backlogAutoReadyLightEnabled` and `groomedAt >= autoReadyLightEnabledAt`) for this very content and still in its file; the item has no other run
    (`backlog_executions_item_active_unique`, whatever the content); `backlog_completed_tombstones` does not hold the content.
    A cancelled or quarantined run keeps its item until the user retries (next `epoch`) or dismisses it. Tombstones are never swept.
  - **`AutonomyLaunchGate.evaluateBacklog`:** switches, circuit breaker, project `autonomyMode` of `branchOnly` or higher, at most 2
    attempts per content and `epoch`, the 1-3 agents shared with the coordinator, the plan queue and the fix worker, the
    `AutonomyQueueBudget`, `Project.autonomyAllowedProviders`, the external boundary, the role support of the agent and quota of 10%
    or more. Unknown limits are asked for once and then follow the rule of 3 launches; after 24 hours the item is quarantined (`quotaUnknown`). A P0 or P1 incident ready for repair keeps one slot free. Only
    `preparing`, `running`, `verifying` and `evaluating` hold a slot.
  - **`AutonomyConflictGraph`:** items of one project run together only with disjoint files, modules and hotspots (shared
    manifests, lock files, `Project.autonomyHotspots` and every protected path). Without a prediction, or beside a self-repair or a
    handoff plan, an item runs alone. A finished branch keeps the locks of its real changes; a cancelled or quarantined run keeps them
    only while its worker runs and for 60 seconds after. If two runs change one file, the earlier claim stays. Projects take turns.
    The user's own chats do not hold the backlog. A queued plan that could start at once keeps one slot free for at most 90 seconds.
  - **Protected files:** they decide only before the start (`protectedPathsPredicted`) and in the conflict graph, not about a finished change.
    `protectedPathViolation` stays for runs of older builds, which can be retried. Switchboard uses `protected-paths.json`; other projects use `AutonomyProtectedPaths.universal` with
    `Project.autonomyProtectedPaths`. An empty or impossible pattern stops the check.
  - **Three zones (`AutonomyPathZonePolicy`, 2026-12-29):** only when `protected-paths.json` has `schemaVersion` 2 (`red`, `yellow`). Version 1 keeps the
    rules above, and `universal` lists are always red with these same rules. Red wins over yellow, whatever the order.
    - Red: a predicted file ends the item before the first turn (`protectedPathsPredicted`). A changed one is restored once and goes back to the worker
      without a new counted attempt (at most 2 returns per `epoch`); the next time the run ends with `protectedPathViolation`. Red files are never delivered.
    - Yellow: tests and review run, but the branch waits as `branchReady` for the user's click. From 6 such branches on, new items with predicted
      yellow files wait; they do not count toward the limit of unreviewed branches. After a click on an outdated branch it is rebased and checked
      again, then delivered; a conflict ends in `rebaseConflict`, which only the user's click hands to the coordinator. Incident repairs follow these zones too (see the self-healing engine).
  - Capability ledger, `source: autonomy`, tool `autonomy_backlog_exec`: `autonomyBacklogExecLaunched`,
    `autonomyBacklogExecBranchReady`, `autonomyBacklogExecPublished`, `autonomyBacklogAutoReadyCancelled`, and `denied` `autonomyBacklogExecQuarantined`,
    `autonomyBacklogExecNeedsNetwork` (an offline run that needs the network) and
    `autonomyCircuitBreakerTripped`. Tool `autonomy_publish`: `autonomyAutoPublishAllowed` before each push of `fullCycle`.
  - Ledger reasons of the assistant (`source: autonomy`, 2027-01-01). `AssistantEngine` writes them; nothing writes `autonomyAssistantRedoRequested` yet, and
    `autonomyAssistantRecoveryDispatched` waits until repairs are connected:
    `autonomyAssistantInvestigated`, `autonomyAssistantShadowLogged`,
    `autonomyAssistantDecided`, `autonomyAssistantGateRefused`, `autonomyAssistantRecoveryDispatched` and `autonomyAssistantRedoRequested`.
- **Watchdog, snapshot and protected paths (E2.1, 2026-12-26, `AutonomyWatchdog`, `AutonomyWatchdogHandling`,
  `WatchdogRuntime/switchboard-watchdog.sh`):** the way back from a self-made build. Nothing starts such a restart yet.
  - Only the user's click in Settings installs the script. Its SHA-256 is `SavedState.autonomyWatchdogSHA256`; the app
    launches only those bytes, owned by the user with mode 0500. There is no MCP tool for the installation.
  - `RestartKind.manual` (`request_app_restart`, menu, phone, Cmd+Q) uses the helper script and `build/.pending`. It never
    reads, promotes or deletes `watchdog/pending/<bootNonce>/`. It replaces a waiting `RestartKind.autonomousWatchdog`.
  - Before shutdown the app checks the script, the bundle hash and signature and `readyForRestart`, and copies its data
    (`takeSnapshot`). Any error keeps the app open, deletes the staged build, ends the batch and moves the incident to
    `quarantined`; the circuit breaker does not count it.
  - A start is confirmed after the state loaded, the coordinator has a project, a connected agent answers and 10 s passed.
    A quit before that writes `clean-quit-<nonce>`, so the script does not take it for a crash.
  - `rollback-report.json` is deleted only after `autonomy-ledger.sqlite` holds the result. `crash_loop` and
    `handshake_timeout` record a P0 incident (crash report redacted, text only with `autonomyMode` on) and open
    `autonomyCircuitBreaker`; other reasons only quarantine the incident.
  - `rolledBackBatches` in `host-directives.json`: the queue moves tasks awaiting live confirmation to `blocked`, and
    frees their install lease and release slot. It grants nothing.
  - `guides/permissions/protected-paths.json` lists files an autonomous change must not touch
    (`AutonomyProtectedPaths`); the base commit must hold the same list as the build.
  - Capability ledger, `source: autonomy`: `autonomySelfBrickRolledBack` (tool `autonomy_watchdog`) and
    `autonomyProtectedPathBlocked` (tool `autonomy_protected_paths`, `denied`).
- **Autonomous fix worker and evaluation (E2.2 slice 1, 2026-12-26, `AgentRoleCatalog.internalRoles`,
  `AutonomyFixEvaluator`):** building blocks only. Nothing starts such a chat, evaluation or restart yet.
  - `autonomy-fix-worker` is an internal role, absent from every picker, project setting and scheduled job. Its profile
    has no extra or shared folders, network, web search, browser, connectors, add-ons, project MCP servers,
    subagents, development env files, Keychain items, proxy credentials or sockets, and always has the command sandbox.
    The `github` and `apple-signing` sets and trusted commands that match theirs are dropped.
  - A profile under its name that is unreadable, unrestricted or in audit mode, and an unknown role ID that starts
    with `autonomy-`, become `AgentRole.unreadableProfile` instead of the project's default role.
  - Its chat directory server has `--no-restart` and no handoff, plan, cross-review, coding worker, app-state,
    schedule, archive or chat-control flags (`chatDirectoryArguments`, `initialChatDirectoryArguments`).
  - `AutonomyFixEvaluator.check` refuses protected paths, a source or script change without a test, weaker tests,
    `L10n.text` without two literals, more than 32 768 bytes and any redaction hit, before a model sees the diff.
    `autonomyFixEvaluateV1` has no tools and 90 s. Another provider judges; the worker's own one only up to
    16 384 bytes (`sameProviderFallback`).
- **Autonomous self-healing engine (E2.2, 2026-12-26, `AutonomyVerificationRunner`, `AutonomyFixEvaluator`, `AutonomyIdleWindow`, `UserActivityClock`, `AutonomySelfHealingEngine`):**
  opt-in (`SavedState.autonomySelfHealingMode == .live` together with `coordinatorAutonomyEnabled`, Switchboard project `autonomyMode` in `.branchOnly` or `.fullCycle`, circuit breaker closed).
  - **All repairs go through `AutonomyBacklogExecutor` (2026-12-29, `RunSource.incident`):** any incident with a `fix` diagnosis gets a run there, with the role
    `autonomy-fix-worker`, its own clone, V1-V3, the review and the shared lane. Every repair stays solo (never joins a train), keeps a 10-minute incident soak, names its
    restart with `incidentID` only, closes no backlog item, and mirrors its state onto the incident. Serious (P0/P1) repairs start, are checked and are installed before backlog
    work, reserve a slot, bypass the backlog cooldown and staged backlog drains, and send an urgent notice, a push and a critical Overview event when waiting for the user; lower
    severities run on the same pipeline without displacing serious repairs or staged builds. `AutonomySelfHealingEngine` keeps only non-delivery incident dispatch (`closeTail`,
    `retrySameWorkspace`, `ignoreTransient`, `quarantine`, `isRecursive`), startup settlement of orphaned non-executor incidents, and `stopStalledTasksForRestart`.
    - Zones: Green is delivered by itself. Yellow waits in `branchReady` for one click. Red is returned once and then quarantined (`protectedPathViolation`); one click hands it
      to the coordinator, and the incident stays open. Waiting for the user frees the backlog at once.
    - Web: the cards of such runs carry `sourceCode: "self_healing"` and get a badge; a waiting Yellow branch and a quarantined run also set `warns`. The code grants nothing.
  - **Narrow internal role (`autonomy-fix-worker`):** built-in internal role in `AgentRoles.swift` (excluded from presets/pickers; unknown `autonomy-*` IDs and unreadable profiles fail closed to `unreadableProfile` on downgrade). Strictly narrower than `Developer`: no `github`, `apple-signing`, extra roots, Keychain items, proxy credentials, add-ons, connectors, browser, web search, subagents, project MCP servers, or development `.env` files; `WorkspaceModel+ChatDirectory.swift` forces `--no-restart` and strips handoff, plan, cross-review, coding-worker, app-state, schedule-control, archive and chat-control flags in both functions. Any `PendingAction` opened by the worker stops it and quarantines the incident.
  - **3-stage deterministic verification (`AutonomyVerificationRunner`):** non-LLM host runner executing scripts materialized from `git archive <baseSHA>` into `watchdog/verify-scripts/<baseSHA>/` (`0700`) under 3 separate `nono` sandboxes compiled from live project settings before each stage (instant `ProcessGroupTerminator` revocation on settings/role/switch change):
    - **V1 (candidate tests):** clean `<baseSHA>` + patch in `$TMPDIR`, no network, no `apple-signing`, no `github`, zero writes to `.build/verification/` or `build/`; host reads exit status and redacted log (`<= 8 KiB`) only after process group exit.
    - **V2 (clean build & sign):** `apple-signing`, no `github`, 0 candidate test execution; host verifies `codesign` CDHash/Team ID + full recursive `bundle_sha256` and stages to `watchdog/pending/<bootNonce>/Switchboard.app` (`0700`).
    - **V3 (live publish after soak):** mediated `github` only here, after verifying `main == baseSHA`, running ancestry, and `.git/config` + `.git/hooks/` SHA-256 snapshot integrity; push section is non-interruptible by soft stop (soft stop during push records `uncertain` -> `.installedUnpublished`).
  - **Independent evaluation (`AutonomyFixEvaluator`, `autonomyFixEvaluateV1`):** deterministic Swift checks first (protected paths, >= 1 added/modified test when `Sources/` or `scripts/` touched without weakening existing assertions, RU+EN `L10n.text` literals, diff `<= 32 KiB`, 0 redaction hits), then isolated 0-tool evaluation preferring another provider via `AutonomyQuotaRouter.select(excluding:)` (same-provider fallback only when diff `<= 16 KiB` with `sameProviderFallback: true`; V1 logs wrapped in `<candidate-test-log-<12hex> untrusted-data="true">`).
  - **Idle window, soak & recovery (`AutonomyIdleWindow`, `UserActivityClock`, `AutonomySelfHealingEngine`):** max 1 Fix Worker on `switchboard`, `attempts <= 2`, `recursionDepth <= 1`, triage hypothesis in `<triage-hypothesis-<12hex> untrusted-data="true">`; `closeTail` only on scheduled/autonomous chats after `GitRunner.isAncestor` on `main`; `retrySameWorkspace` max 1 when `outcome != .uncertain`; deterministic stop of confirmed stalled background tasks on `restartRequested` (`autonomyStalledTaskStopped`); daytime 08:00–01:00 requires >= 10 min user idle + `readyForRestart`, night 01:00–08:00 immediate on `readyForRestart`; 10-minute `.postRestartSoak` before V3 publish; 30-minute post-deploy attribution window; `.installedUnpublished` exposes Retry Publish / Revert to Previous Build in Overview; `.publishing` reconciles on startup via `status.json` + read-only `git ls-remote`. Normal coordinator keeps `CoordinatorWakeupBudget.Bucket.taskLaunch`.
  - **Soak blame and window fairness (2026-12-28, `AutonomyDeploymentCoordinator.blamedIncident`):** incident repairs and backlog builds share one rule. It ignores turns started before `healthyAt` and corroborated provider outages; it blames a `.p0`, `unexpectedRestart`, `diagnosticError`, a Switchboard `.p1`, a failure of every turn after the restart, or `.p1` in two chats. A soak without turns logs `soak_zero_turns` and must pass `worksAfterStart()` before V3. A backlog window lost only to the user's activity or a manual slot returns the run to `.branchReady` without a new test or review and waits up to 24 h; three other window failures end in `.branchOnly`.
  - **Capability ledger (`source: autonomy`):** `autonomyBacklogExecLaunched` (`autonomy_backlog_exec`, superseding historical `autonomyFixLaunched`), `autonomyFixQuarantined` (`autonomy_fix`, `denied`), `autonomyAutoPublishAllowed` (`autonomy_publish`), `autonomyCircuitBreakerTripped` (`autonomy_breaker`, `denied`), `autonomyStalledTaskStopped` (`autonomy_stalled_task`, `used`).
- **Modular prompt delivery (`AgentAutonomy`):** compact core + capability-gated addenda
  (`heavyWork`, `browsers`, granular `switchboardTools` with split `hostLog`/`hostRestart`,
  `hasSettingsProposalInbox`, `claudeBoundary`), synced with `AntigravityToolGuidance` and
  `SettingsProposalInbox.instructions(shellEnabled:)`.
