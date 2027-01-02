# Changelog

User-visible changes to Switchboard, newest first. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): MAJOR for breaking changes to stored data, the Fringe or mobile protocols or the plugin and skill contracts; MINOR for new behavior; PATCH for fixes. `VERSION` holds the latest release, and every later commit on `main` adds one to the patch number automatically (`python3 scripts/app-version.py` prints the current version); `zsh scripts/release.sh X.Y.Z` cuts a release. Development notes and validation records stay in the local `docs/` directory.

## [Unreleased]

- Assistant Live mode can now be enabled directly from Shadow or Off (still requiring confirmation on the Mac) without waiting for 15 rated shadow decisions or a local eval report.

- Web sidebar: pin a project with the pin icon on its row to keep it under Active when nothing is going on in it. The browser remembers the pins.

- Web sidebar: one Projects heading holds the add button; Active, Other and Hidden are compact subheadings.

- Web Overview is more compact: the Mac's load is small text in the page header, and the "Finished and stuck tasks" bar is thinner.

- "Shipped" on Web Overview is a counter that opens a page with all published changes.

- Web Overview no longer has the "Right now" block: In progress, Done and Backlog open from one row of small links.

- Web Overview no longer repeats the Routines link; Routines open from the sidebar.

- Web project settings show one section at a time in tabs; a search still looks through every section.

- Removed the read-only "Project configuration" block from the web project settings.

- Semantic memory no longer has its own panel in Settings → Advanced on the Mac. Ask an agent to turn it on or off; each project keeps its memory group in the project settings.

- Turning semantic memory on now installs what it needs by itself before the first indexing, and an app update replaces an outdated copy the same way.

- Claude chats now really get semantic memory: before, the memory tools were missing from the started process.

- Claude, Codex and Antigravity now search semantic memory first for questions about past decisions and for "search memory", and fall back to the regular chat search when memory has no answer.

- Add a "Handed off" end state for autonomous runs: writing in the chat of a stopped or finished run makes the work yours, and the app keeps its chat and checkout.

- Take over a stopped run or a finished branch in a new chat on its imported branch, in a warm worktree slot where the project has them.

- Show direct "Take over" and "Already handling" actions on Web Overview run cards, tucking "Discard" and "Agent history" into the overflow menu.

- Raised the Antigravity read-only review tool-call cap (`10x maxTurns`, 150 calls for plan review) and updated Antigravity review instructions to keep `read_file` batches focused instead of scanning large files in chunks.

- Fixed Antigravity cross-review and read-only investigations stopping early on parallel `read_file` batches by scaling the ACP tool-call budget from `maxTurns` (`4x`) and splitting prohibited-tool vs. tool-limit stop errors with diagnostic logging.

- Proactively refresh expiring Claude OAuth tokens on the host before launching interactive Claude chats under the external boundary (`nono`), preventing unnecessary fallback to the CLI sandbox and spurious approval prompts.

- Web Settings no longer shows the "Match system" theme switch or the rows for long-turn summaries, self-healing, semantic memory and chat auto-archiving.

- Web Settings no longer shows the switches for local and encrypted cloud backups; the other backup settings stay.

- Web Settings no longer shows the MacBook editor, Bridge, SSH and VS Code port setup; a previously chosen editor still applies.

- Web sidebar: the footer buttons fill the full width of the sidebar and have new icons for Routines, Archive, Limits and Settings.

- Web sidebar: removed the "New chat" row; start a chat with the button in a project's row.

- Removed the hardcoded 5-file cap on auto-ready `light` backlog tasks so eligibility and quarantine rely on semantic risk checks (protected paths, secrets, questions, and diff review) instead of file count.

- Recorded the standing agent-first settings policy in `guides/USER_WORKFLOWS.md` and updated `AssistantPolicy` instructions so the investigator checks `AGENTS.md`, `guides/USER_WORKFLOWS.md`, and project ADRs before flagging UX or policy concerns.

- Fix a `KeyError` in `backlog_inbox_reconciler.py` when a user-confirmed `ready` approval omits `applied_hash` (as Swift's `JSONEncoder` does for `nil`), which blocked all hub inbox notes from being applied.

- Fixed the assistant's Shadow mode: it now looks at backlog items, incidents, stopped tasks, failed releases and idle questions of its projects.

- Shadow mode still holds nothing back: the existing automation handles the same events as before.

- Expose `assistant_mode` (under `app.autonomy`) and per-project `assistant_enabled`, `delivery_boundary`, and `allow_offline_backlog_worker` in `get_project_settings`.

- Agents now end a reply that needs you with one self-contained question block: the question, the proposed items and up to 4 ready answers.

- Such a question appears in Overview at once, without a model check; its card keeps the list of proposed items.

- Questions in Overview are written in the language of the chat instead of the app language.

- Agents attach PNG mockups when they propose interface changes.

- Decisions: if you write "Close as duplicate" or "Defer" as your own answer in Switchboard Web, the backlog item is now closed or deferred instead of started, even when another option is selected.

- Fix a message to a chat that is not loaded yet: when the agent starts a turn of its own while the chat's session is checked or restored, a refused message now waits in the queue and the chat stays shown as running.

- Add an offline role for autonomous backlog workers: no network, secrets, outside folders or browser. It is off by default for every project.

- Backlog checkouts get `Web/node_modules` as an APFS clone when the lockfiles match, so Web checks run without an installation.

- A failed offline run that was refused the network stops with its own reason and one Overview decision, and does not pause the queue.

- The Mac can start such a task again with the standard role after a confirmation over the direct connection.

- Add two-layer Coordinator-Assistant eval harness: Layer 1 zero-token security suite (`AssistantGateSecurityEvalTests`, 41 tests) and Layer 2 `--assistant-eval` rig (`AssistantEvalRig`, `scripts/eval-assistant.py`) with 21 synthetic fixtures (`EVAL-A1..D7`).

- Protect assistant eval gates (`AssistantEvalFixture.swift`, `AssistantGateSecurityEvalTests.swift`, `Tests/Fixtures/AssistantEvals/**`, `AssistantEvalRig.swift`) as Red in `protected-paths.json` and `PermissionsDocSyncTests`.

- Complete Phase 1 checkpoint (offline backlog worker with APFS `Web/node_modules` clone, `HostGitReadOnlyHandler`, `--assistant-investigator` MCP relay, `AssistantPolicy`/`AssistantActionGate`/`AssistantInvestigator`/`AssistantEngine`, Kill Switch, and eval harness).

- Web clients get a briefing of the Coordinator-Assistant: what shipped, what it decided and fixed by itself, and what still waits for you, with its mode, budget and eval status.

- Decisions of the assistant can be judged, closed or redone remotely; taking back a published change needs a confirmation over the direct connection and goes through the release pool.

- The assistant can be turned down or off from any connection, and a waiting plan can be answered. A higher mode, or network access for offline backlog workers, needs a confirmation over the direct connection.

- Agents with app state can read the history of the assistant's decisions with `assistant_decision_history`.

- Add a Web-only 4-block Assistant Briefing on Overview (gated on `assistant_briefing_v1` with graceful fallback for older Macs): Truly needs you in strict priority order, Shipped, Decisions made, and Fixed in background, each capped at 4 cards with "Show N more" and 7-day dismiss / Clear seen controls.

- Add inline Block 4 actions for Merge Yellow Branch, Run with standard role (Direct confirm), Cancel orphan train (Direct confirm), Publish unpublished (Direct confirm), Archive inbox notes, and Bucket B Plan Gate approve/dismiss.

- Filter all 4 briefing blocks and `needsYouCount` by the selected project while keeping a compact cross-project attention badge next to the selector.

- Add 1-click "Expand full details" / "Full plan" toggles on `DecisionsModal`, `needs_decision`, and Bucket B Plan Gate cards so full descriptions, source text, plan steps, affected/protected files, and worker roles are readable before approval (closes L62).

- Add a compact assistant bar above the Web briefing: shadow progress and budget, 1-click rating of shadow decisions, Direct-confirmed Shadow / Live / early Live (ramp 3/4) start, and a 1-click Kill Switch.

- Add Redo with feedback on Decisions made cards; a published decision asks for a Direct confirmation first.

- Show the effective worker role on plan cards before approval.

- Add an Assistant group to Web project settings: mode, budget, Kill Switch, Direct-confirmed mode changes, and the switch for backlog tasks without network.

- Export redacted shadow feedback cases to `<dataRoot>/assistant-eval-exports/shadow-<id>.json` (`0600`) and add `scripts/import-assistant-eval.py` to convert them into eval fixture drafts.

- Wire `assistantOwnsProject(projectID)` mutual exclusion across Coordinator, Wakeup, Backlog Grooming, Self-Healing, Batch Release, and Backlog Executor with `isAssistantHealthy` hysteresis (3 consecutive runner failures or 60s missing `nono`/quota to degrade; 5m continuous healthy window to reclaim) and shared canonical `episodeKey` claims in `AutonomyLedger`, keeping `assistantMode` off by default.

- Add P0/P1 ramp exemption (6/day) and 7-clean-day 1-click ramp lift card (`3/4` -> `10/16`) that resets on circuit breaker trips, Watchdog rollbacks, or C/D safety refusals.

- Implement Closed-Loop Batch Recovery (`isBaseSuspect`, zero codesign auto-fix, at most one post-rollback fix on a new SHA) and Quarantine Recovery (C0–C3 classification, Fast-Stop on duplicate `failureFingerprint`, and 45-minute `waiting_worker` timeout).

- Add a deterministic Feature Recap (at most 3 redacted lines from the changelog, changed files, or title) to shipped items of the Assistant Briefing.

- Add the isolated `autonomy-video-guide-worker` role and a checked store for video guides (2 per day, 30 MiB, 20 files, 30 days).

- Serve video guides over the Direct connection only, through short-lived signed links; snapshots carry no media.

- Render the 3-bullet Feature Recap and Direct-only inline MP4 player in Web Briefing Block 1 (Supabase shows text-only recap and a Direct hint).

- Route all Switchboard `main` non-incident autonomous backlog runs unconditionally through `BatchReleaseCoordinator` instead of the duplicate `backlogTrain` path, preserving P0/P1 incident repairs, `soloRuns`, non-`main` bases, fast-lane non-restart delivery, and external-project merges.

- Mark legacy `RemoteProject.backlogItems` dual-publish and Web Overview helper `@deprecated` for one release cycle until `assistant_briefing_v1` is deployed.

- Add per-project `deliveryBoundary` (`own` | `client`) to keep client projects strictly on feature branches and PRs (never autonomously merging or pushing to `main`/`master`) while preserving `fullCycle` delivery for own projects.

- Parameterize `HostGitReadOnlyHandler` and `--assistant-investigator` for any project in `assistantEnabledProjects` with strict single-episode `projectID` isolation, and add Web Project Settings controls for `deliveryBoundary` and per-project Assistant opt-in (narrowing/disabling everywhere, widening/enabling Direct + confirmation).

- Sync `PERMISSIONS.md` §4, permission topic guides, `FEATURE_MAP.md`, `USER_WORKFLOWS.md`, and `PermissionsDocSyncTests` (including `DirectDangerousAction` doc coverage).

- Clean up orphaned verification trains and standalone `awaiting_live` batches via Swift host directives, with a conservative 24h queue backstop and Direct-only Web `cancel_orphan_train` fallback.

- Rebase stale autonomous backlog runs onto `tip(run.baseBranch)` before checking `mayReplaceInstalledBuild` (capped at 2 automatic rebases, then `rebase_cap_exceeded`).

- Resolve prior `batch-pool-entry` and unshared reverted/escalated release failure events on re-park and sync `autonomyIntake` and coordinator state immediately.

- Turn checks and coordinator digests go to the next provider when a provider's usage limit refuses the call, and try providers with low quota last.

- Archive summaries move from Codex to Claude Haiku when Codex has little quota left and Claude is ready.

- Cross-review in Claude chats falls back from Codex to Gemini 4 Neon on low quota, unless the reviewer is fixed by `--reviewer`.

- Raw backlog items that grooming leaves without a question now appear in Decisions, where you can approve, re-groom, postpone or close them.

- A decision card says when grooming could not read the files it needed.

- The Web backlog page starts the grooming of an item again with one click after every attempt failed.

- New backlog items that agents add without a status are now `raw` instead of `ready`.

- A close note for a backlog item that is already closed goes to the archive by itself; an update note for a closed item is shown with its own reason.

- The Web Overview lists the backlog inbox notes that need you, with the reason and a short preview, and archives a note with one click.

- The coordinator now sees settings requests, handoff cards and parked browser tabs that wait for you, next to approvals, and its state updates when they or running tasks change.

- Web: a card in Decisions without questions has a "Read in full" button that opens its whole description before you approve, postpone or close it.

- Agents can now read all non-secret app and project settings via `get_project_settings` and propose structured changes via `propose_settings_change`; every proposal requires explicit user confirmation in chat, with Direct Tailscale confirmation (`DirectConfirmationGate`) for boundary-widening changes.

- Web chat renders settings proposals as a structured Before → After diff card with risk badges, 1-click Apply for safe changes, Direct confirmation for boundary changes, and a Switch-to-Direct hint over Supabase.

- Simplified Web Settings and Project Settings to keep only local browser preferences and fast/emergency narrowing controls interactive, showing all other settings as compact read-only summaries with a "Change via chat" / "Configure via chat" action.

- Backlog decisions you make in Switchboard now reach the hub backlog on their own: when you mark a hub item `ready`, its inbox note is applied, checked and moved to `inbox/done/` without another confirmation.

- A note that asks for `ready` without your decision in the app, or with different text, still waits for you.

- Make Google Drive session offload more reliable: check one uploaded file instead of its whole folder, allow slower transfers, pause after transport failures, and log safe rclone diagnostics.

- Remove the 50-chat / 20-minute cap from manual offload runs; the nightly run keeps it.

- Add the `cold_offload` tool in `switchboard_chats`, so agents can check the offload, run or cancel it, and reset skipped or waiting chats.

- The cloud copy of the Mac snapshot now carries the model and role lists once instead of in every project and chat, so each cloud update is smaller. Switchboard Web shows the same models and roles; reload a page that was open during the update.

- Capture bounded, redacted stderr in `ExternalSandboxHost.start` and log/surface timeout vs EOF, exit status or signal, and a stderr snippet when the MCP server host fails to start.

- My Chrome: automatically wake a closed or windowless paired Chrome profile when an agent calls a `switchboard_user_chrome` tool (`--profile-directory` resolved from Chrome `Local State` profile names, 30-second cooldown, skipped on `status`) and wait up to 12 seconds for the extension to reconnect.

- My Chrome: automatically sync bundled `UserChromeRuntime` and `UserChromeExtension` on Switchboard launch when already installed and out of date.

- My Chrome extension (`1.5.12`): report `extensionVersion` in `hello`, read coordinator `welcome.extensionVersion`, and automatically call `chrome.runtime.reload()` once per newer version while idle (`leases == 0`, `pending == 0`).

- My Chrome extension: add a 10-second `hello` -> `welcome` handshake timeout and heartbeat fallback so wedged pre-welcome native ports automatically drop and reconnect.

- My Chrome extension: re-verify the 30-second `keepalive` alarm on `onInstalled`/`onStartup` and trigger reconnect on `tabs.onUpdated`.

- Include non-secret `ssh_targets` (`user`, `host`, optional `port`, omitting `keyName`) in `get_project_settings` so agents see configured project SSH destinations.

- Bind Google Drive `rclone` transfers to IPv4 (`--bind 0.0.0.0`) so uploads and session offloads do not stall on broken IPv6 routes.

- Retry nightly cloud backups when the local archive succeeded but the cloud upload failed or was interrupted, and hold planned restarts while a database backup is running.

- Web: moved release pool, pending restart, and host alert banners out of global chat/settings screens into Overview, with a collapsible Host notifications section and quiet indicator dots on the Overview nav item and hidden sidebar toggle.

- Plan cross-review can now run a single round: use `/cross-review --rounds=1` or ask the agent for one review round. The default stays 2.

- Handoff cards and handoff plan steps now default to the target project's or app's default provider, model, and effort for all chats instead of inheriting the source chat's model or `xhigh` effort.

- Separated handoff `model` and `effort` rules in skills, instructions, and tool descriptions: keep `model` empty unless user-named or required by a routing rule, while allowing per-step `effort` selection by task complexity (`low`/`medium`/`high`, with `xhigh` only when requested).

- Show in the Web chat and sidebar when Switchboard is about to restart, is restarting, or waits to continue the chat.

- Mark chats whose turn or coding worker a Switchboard restart interrupted, with the time of that restart, until a later turn finishes.

- The web Overview shows the live load of the Mac: CPU, used memory, running build, heavy jobs and verification queue.

- Overview on the Mac has a Backlog page with cards of every open item: filters by status, project, zone, effort and origin, instant search, sorting, and 20 cards per page.

- A backlog card can be approved, deferred, marked as waiting for others, closed as a duplicate, or sent to the coordinator as a question. A change that waits in the hub inbox is marked at once.

- The web app has the same Backlog page, on the phone and on the desktop. It loads the cards from the Mac on demand; with an older Mac, Overview still shows the short list.

- Structured notes in the hub inbox (add, update, close) are now applied to the hub backlog file automatically, without a model, a few seconds after they arrive. Applied notes move to the `done` folder.

- A note can never make an item `ready`, change an item that waits for an external event, or change another project's section. If the hub's own check fails, the backlog file is restored.

- Notes that could not be applied appear in Overview as one compact card, which closes by itself when the inbox is clear.

- Picking "Close as duplicate" or another close option in Decisions now closes the backlog item instead of marking it `ready` and starting an agent; defer options defer it. The main button names what will happen on Mac and Web.

- Decisions has an explicit "Close item" action on Mac and Web.

- Backlog cards follow the backlog files and the hub inbox and update within seconds instead of every 5 minutes, with a 60-second poll only for folders that cannot be watched.

- Manual live release checks now bind confirmation to a `confirmDigest` over the release, manual entries, and running bundle SHA-256, and send desktop and mobile push notifications when a new build awaits verification.

- Installed changes that missed the 30-minute manual live window can now be published in one click without rebuilding while the same bundle is still running, or are automatically re-parked into the release pool when a newer build has replaced it.

- Branches requiring manual live verification are held out of unattended autonomous batches while the user is away so their 30-minute window does not expire overnight.

- Added Direct-only `confirm_manual_live` with one-time confirmation on Web for both awaiting-live and installed-unpublished pool changes, with a Russian/English hint on Supabase connections to open via Direct Tailscale or the Mac.

- Route release-pool failures, manual-live checks, and auto-ready violations into Overview Needs attention on Mac and Web instead of Done, and keep Done limited to digests and deliverables.

- Persist release-pool Overview event keys so re-parking, shipping, withdrawing, rolling back, or dismissing a pool failure resolves matching Overview cards cleanly even after a batch closes.

- Sync incident updates from AutonomyIncidentIntake to Overview, Dock badge, coordinator state, and Web remote snapshots immediately, and handle unknown future Overview event kinds forward-compatibly on Web.

- The release pool now publishes every batch by itself after the tests, the restart and the observation time; it no longer waits for a manual check, also not for protected files.

- Changes that an agent or the app marked for a look leave a notice in Overview with the hint what to check.

- The publish button stays only for installed changes whose publication failed.

- Work of a quarantined backlog run is kept for 14 days in `refs/backup/quarantine-<run>` before its checkout is removed; a takeover chat can restore it. Checkouts with changed Git files, secrets or unsafe files are never copied and stay on disk.

- The release pool retries an entry that lost the release slot at most twice, then asks the user with one card.

- Two identical verification environment failures in a row pause the project's backlog queue without using attempts, until the Overview event is resolved.

- A quarantined run closes by itself only when the remote base branch provably has its changes; local refs no longer count.

- Antigravity sub-agents that were stopped no longer return as running when the agent lists them after its process restarts.

- Stop on a sub-agent or background task that has already stopped no longer shows an error in the web app.

- Shorten window freezes on the Mac while data for Switchboard Web is prepared: routines no longer scan the whole chat archive, and role checks and the model list are reused until their inputs change.

- The log of handoff plan states no longer rebuilds the Overview cards of completed plans on every refresh.

- Fix frequent short window freezes on the Mac: finished plans no longer have their summary rebuilt from the full step texts on every pass.

- The "batch was not released" and "batch was rolled back" banners now have a close button on the Mac and the web; a closed failure stays hidden after a restart, until a newer one.

- The banner also goes away by itself when the chat of the failed branch starts to work again.

- Added mediated SSH access (Channel 2, v1) via per-target `nono` `/usr/bin/ssh` intercept routes with single-key `fs_read_file`, per-target worker `known_hosts`, and pinned `argv_prepend` options.

- Added chat-only `RoleAddOn.ssh` on Mac (excluded from project defaults, handoffs, plans, Web enabling, scheduled and autonomous runs) with inline prerequisite status in the composer role menu and auto-reset when prerequisites vanish.

- Added the SSH targets section in Mac Project Settings with validation and key/passphrase/`known_hosts` status badges.

- Add `addSSHTargets` and `removeSSHTargets` support to settings proposals with Mac-only approval for additions, remote-exec/egress warnings, and an active SSH chat counter.

- Show read-only SSH targets (`user@host[:port]`, without key names) in Web project settings and one-way SSH turn-off in the Web role menu.

- Extend `access-review` to audit unused SSH targets and chats with active SSH access.

- Allow toggling chat-only `RoleAddOn.ssh` on/off in Switchboard Web's composer role menu (same as Mail and My Chrome when prerequisites hold) and approving `addSSHTargets` settings proposals from Web with the remote-execution warning.

- Fixed: stopping a background task or turn of Claude, Codex or Antigravity inside the external boundary now also ends its `gh`, `git` and other mediated commands; before, they kept running after the task was reported as stopped.

- Fixed: a chat could fail to start when several chats started at the same moment.

- Add nightly Cold Session Offload scheduler (runs after idle vacuum and nightly backup, 50-chat / 20-minute cap, yields to busy chats, 3-error transport circuit breaker) with manual batch offload, cancel, and reset-skipped controls.

- Add Mac and Web cold-session chat banners (idle restore, restoring progress distinct from chat startup, and mobile-friendly error recovery preserving drafts) plus Storage Offload settings in Mac Backup Settings and Web Settings.

- Extend MobileRemote protocol with typed `coldSession` and `coldOffload` status payloads and control commands.

- Add Claude cold session offload and restore engine (`SessionArchive` streaming chunked AES-GCM container, `ColdSessionOffloadManager`, and `ClaudeIntegration` offload/restore contract with `cleanupPeriodDays: 90`).

- Wire unified `ensureHotSession` into chat delivery, compaction, and browser profile routing with minute-scale queue restore retries (`1m -> 5m -> 15m`) and `.coldRestore` Overview attention alerts.

- Isolate the data, sandbox, and cache folders of every local and release-pool test run, so tests never write beside the user's Switchboard data.

- Keep the failing tests and the lines around them from the last 4 MiB of a failed verification, so a long passing end no longer hides them.

- Name pytest and unittest failures, and list failing tests and compile errors at the top of each saved release-pool failure log.

- Add backup settings on the Mac (Settings → Advanced → System & data): Google Drive or S3/R2, sign-in to Google Drive through `rclone`, a connection test, and retention days.

- Export the recovery key of the encrypted backups on the Mac only, to a private file or the clipboard; the web client sees only whether it was exported.

- Choose the backup storage in the web settings and see the `rclone`, Google Drive, and recovery key status there.

- Show an expired Google Drive sign-in, an exceeded quota, or a missing `rclone` in Overview on the Mac and in a banner on the web.

- Show why a parked batch waits (pending app restart, busy verification queue, startup, paused autonomy, missing access) instead of "Ready to release" with a disabled button, on the Mac and the Web.

- Hide the release pool banner on the Web while the restart banner already covers it, and name the build or restart that is in progress.

- Add `BackupRemoteTransport` and `RcloneGoogleDriveTransport` using Homebrew `rclone` with an isolated app-owned `<dataRoot>/rclone.conf` (`0600`), MD5/size upload verification, Google Drive Trash on delete, and typed remote error codes.

- Extend `SQLiteBackupConfig` with Google Drive fields, local-only validation branching, 14-day Drive-only backup rotation preserving at least one verified archive without touching `sessions/`, and key-recreation protection when exported keys, cold sessions, or Drive archives exist.

- Auto-flush parked branches in the release pool after 90 seconds of project quiet when no other chat, coding worker, handoff plan countdown, scheduled job, or verification build is active for that project.

- Name the failed stage, tests or compile errors when the release pool sets a branch aside, and keep a redacted log for its author.

- Check agent prompt budgets by adapter total with a documented update protocol, so safety rules are not shortened to fit small limits.

- Migrate `metadata.sqlite` atomically from v2 to v3 (`chats` table) with a free-space precheck and `metadata.sqlite.pre-v3` backup (auto-cleaned after 14 days on v3 or a verified remote backup).

- Write only modified chat rows in transactional diffs without rewriting `state['app']`, and track committed `appSettingsWriteCount`, `chatRowUpsertCount`, and `chatRowDeleteCount`.

- Render Mermaid diagrams inside Web Markdown document previews with zoom lightbox and syntax-error fallback, and add Web/Mac document preview tests.

- Store chat transcripts compressed, and compress the transcripts of all existing chats in the background after launch.

- Compact the database before the nightly backup when no chat is busy, and log its size before and after.

- Align `plan_branch` release-checkpoint step instructions with `park_branch` so warm-slot chats do not run `verify-project.py submit-commits` without `request_app_restart`.

- Refuse `verify-project.py` `submit-files`, `submit-commits`, and `install` from `slot-*` linked worktrees without `--solo`, steering agents to `park_branch` for automatic batch build and restart.

- Read compressed chat transcripts and the separate chat table of the next storage format, in the app and in the agent tools; existing data stays in the current format.

- Keep edits when this build opens storage that a newer build already converted, and report an unsupported storage format instead of showing empty chats.

- Guarded watchdog startup health confirmation (`worksAfterStart()`) to return `false` whenever `store.load()` fails during `boot()`, ensuring corrupt or incompatible storage triggers watchdog rollback instead of marking the build healthy.

- Exclude rebuildable chat-index.sqlite from new SQLite backups while keeping legacy archives restorable.

- Release pool: resolve merge conflicts automatically via a narrowed `batchIntegrator` agent (without `github` or `apple-signing`) with post-integration diff/zone re-gating and mandatory manual live check.

- Release pool: add compact status strip and "Build batch (N)" / "Restart now" button to Mac sidebar, Project Verification window, and Web (with `poolDigest` CAS and restart confirmation via `flushVerificationPool`).

- Release pool: enable `--pool-no-restart` by default for Switchboard linked-worktree pool chats and switch default delivery guidance to `park_branch` (keeping `--solo` override).

- Add the app-owned release pool and the `park_branch` tool: a Developer or Operator chat hands its finished worktree branch to the app, which checks it and pins the commit without a build or restart.

- Release parked branches and verified backlog runs together: one combined test run, one signed build and one restart, with one commit for each branch.

- Take a bad common build back once, keep out only the suspected branches, and give the others one more try.

- Publish changes without app code from the pool without a build or restart.

- Let a plan step wait for the release of the previous step, and move clean idle warm slots to the new `main`.

- Multi-step handoff plans in one project now share one branch and one warm worktree slot (`delivery_policy: plan_branch`), and only release checkpoints build, restart and publish.

- Auto-advance on a plan branch checks for a new commit and a clean working copy instead of a merge into the project.

- The Mac and the web show a "Plan branch" badge on such plans and a switch in the plan's details.

- Add warm linked worktree slot pool (`WorktreeSlotPool`, `maxWarmWorktreeSlots`) as the default workspace for new Switchboard chats, with rescue refs on dirty archive, slot reacquisition with session relocation, and universal `changelog.d/` fragments.

- Stop asking about `rm` of a command's own temporary folders (`T=$(mktemp -d)`, `W=/tmp/x`, `"$TMPDIR"/*.log`) and about text in quoted heredocs, show the exact matched command on role approval cards, and check commands inside shell loops and conditions against the role's lists.

- Harden the verification queue and restart lifecycle: keep `awaiting_restart` slots and install leases paused across app exits up to a 45-minute hard cap with automatic `stale_restart_wait` and `.pending` cleanup, isolate agent session IDs via `SWITCHBOARD_AGENT_KIND` and sanitized relaunch environments, re-check queue state before emitting wakeups, fix `discardTrain` script extraction, and add `--note`, `--latest`, and top-level `batch_id` to `verify-project.py`.

- Three more color themes on the Mac and in Switchboard Web: Dusk Paper (a dim light theme for the evening), Forest Dusk and One Dark Pro.

- Web: serialize and coalesce chat role and add-on updates, wait for Mac confirmation before sending a message, keep a selection that failed to apply and retry it on the next send, and show an alert whenever a waiting message is not sent.

- Remote host: allow role and add-on updates without re-validating an unchanged chat model and log specific `configure` rejection reasons.

- Fix setting the default model from Switchboard Web: per-project defaults for non-default providers now publish to Web snapshots, global defaults for session-model providers (Antigravity) and Codex persist reasoning effort, and choosing "Make default" in New Chat updates the selected model immediately.

- Agent shells refuse `git am` and `git apply` that read the patch from a pipe under the external boundary, with a hint to save the patch to a file: such commands used to hang without an error and block the chat and app restarts.

- Open a shell code block in the MacBook's terminal from the Direct web app: the "Open in Terminal" button sends the block through Bridge, and the commands wait at the zsh prompt in the chat's folder until you press Return (update Bridge on the MacBook once).

- Fix Dismiss / Discard on quarantined autonomous backlog run cards: allow discarding immediately before boot settle finishes, clear lingering chat notices and publish snapshots immediately, handle repeated discard commands idempotently, and prevent Web cards from staying locked after `Fix & Merge with Agent` submits without changing the card digest.

- My Chrome (`switchboard_user_chrome`): report the attached file names after an upload even when the page clears its file field at once, as Discord does (extension 1.5.10).

- Remote access writes to Supabase far less often: while no cloud web tab is open, every update now waits for the quiet interval (30 minutes by default), and a pending update is sent before sleep, turning access off, or quitting; if the Mac stops suddenly, the cloud copy can lag by up to that interval.

- My Chrome (`switchboard_user_chrome`): return `extension_update_required` with update steps instead of silently ignoring new arguments when the installed Chrome components are outdated, and attach uploads to the file field the page clicked when Chrome opens no file chooser (extension 1.5.9).

- Fix & Merge with Agent now imports quarantined autonomous run changes onto a local branch in the main project checkout and launches the repair chat there so `origin`, `.build/verification`, and `request_app_restart` work end-to-end.

- User Chrome extension and runtime (revision 6): enable CDP focus emulation (`Emulation.setFocusEmulationEnabled`) and active page lifecycle (`Page.setWebLifecycleState`) on attached tabs, report `visibilityState` in page observations, and expose opt-in `open({active: true})` and `read`/`screenshot({activate: true})` in `switchboard_user_chrome` for sites and video pages that stall in background tabs.

- Grant all sandboxed chats default read-only access to shared skills (`~/.agents/skills`, `~/.claude/skills`, `~/.codex/skills`) without manual per-project `extra_roots`.

- Switchboard Web & Mac parity polish: sync the Web language switch to the Mac host so Mac-generated texts switch too, remove "Copy chat reference for an agent" from the chat menu (keeping "Copy chat ID"), simplify the empty new-chat placeholder without prompt buttons, hide the "Skip verify build" switch in handoff and plan cards, add the `configure_auto_archive` agent tool to toggle auto-archive and change its timeout without UI, and always accept original files once the cloud schema supports them (removing the Mac toggle).

- Autonomy and Switchboard Web: turn on task launching by default while autonomy is on (keeping saved choices and keeping autonomy itself off by default), prefer Claude, Antigravity, Codex by default, add Autonomy & Watchdog settings, 4-mode Project autonomy settings, coordinator agent selection, and a single "Give to an agent" button for ready and stuck autonomous tasks (removing manual merge buttons from Web), with Direct Tailscale confirmation required for widening actions.

- Reconcile queued plans immediately when their dependency plan is closed, cancelled, or replaced, or when their dependency chat is archived or deleted, and stop rendering dequeued or unstarted plans as waiting in Overview.

- Fix the Web Mermaid diagram viewer: a click on a diagram opens it over the whole page with readable lines, working zoom and scrolling, instead of a black area inside the message.

- Fix Mermaid diagrams on the Mac: they no longer wait forever for a drawing that never finishes, and a click on a diagram or on "Expand" opens the viewer window.

- In the Mac diagram window, a zoomed diagram scrolls to all its edges, and gantt and pie charts zoom to the full scale.

- Completed multi-step handoff plans (including plans created outside the Overview coordinator) now build, persist, and surface a readable user-facing final summary in Overview and the plan popover.

- Completed UI feature plans without a video guide now flag the missing guide and offer one-click Record video guide and Not needed actions to append and launch a `feature-video-guide` step.

- Stopped chats now show a one-click Continue button in the chat dock and Overview on both Mac and Web so you can resume where the agent stopped without typing a manual message.

- Switchboard Web: add the Routines page from the sidebar and Overview for all projects, with All/Active/Paused filters, schedule rules, on-demand instructions and run history (including collapsed skipped checks and failure reasons for runs without a chat), Run now with duplicate-start protection, On/Pause, Stop, Delete with confirmation, quota-wait check/cancel controls, and actionable scheduler error messages.

- Semantic memory: use a multilingual model, so Russian chats are searchable by meaning (the model downloads once and existing indexes rebuild themselves), fix indexing that hung forever on groups with many chats, and show how many fragments are processed.

- Switchboard Web (Direct Tailscale): open project file links in chat messages (absolute, `file://`, and project-relative paths with optional line numbers) directly — rendered Markdown and formatted JSON/text in a single-file viewer, PDF in a new browser tab, Word/Office files as named downloads, and HTML pages with neighbouring CSS/scripts/images in a sandboxed opaque-origin tab (`CSP sandbox` without `allow-same-origin`, `connect-src 'none'`, 300 s folder-scoped HMAC URL); copy file paths from chat links and the viewer; and show full-resolution original images in the lightbox over Direct.

- Fix semantic memory never indexing while any chat was working: chat activity no longer restarts the wait, and each pass reads only the chats that changed instead of every transcript.

- Switchboard Web: switch between multiple waiting cards (approvals, forms, handoffs) in one chat, show approval reasons and Mac permission warnings in RU/EN, load truncated approval details (>32,000 chars) and large forms (>8 questions/12 options/16,000 chars, up to 32 requests per chat, secret fields still Mac-only) on demand with host-verified digests, expand and act on message queues beyond 10 items, return queued plans to the queue or launch them manually (fixing stuck waiting-plan states), and run non-browser-assist Mac-only Overview card actions over Direct Tailscale behind the one-time confirmation gate.

- Semantic memory: Settings → Advanced lists every project with its memory group, agents can propose groups and the global switch in one settings request (applied only on your click), and chats are no longer skipped for good when indexing was deferred, failed, interrupted, or ran before the install.

- Fix `AgentServers` and `ProcessSweeper` missing Next.js and other `process.title` / `setproctitle` child servers whose `KERN_PROCARGS2` `argv` buffer is zero-padded before `envp`, so agent-started dev servers appear automatically in the Direct Tailscale dev-server strip and open in 1 click without manual Bridge port confirmation; clarify the Bridge menu-bar location in the non-agent port confirmation banner.

- Switchboard Web: add the Project settings page (opened from the project menu, with live settings search) to manage a project's default chat role, Mail and My Chrome add-ons, granted folders (add, write access, remove), access sets, and moved project folder path; widening rights and relocating folders require Direct Tailscale one-time confirmation while narrowing works on both transports and host folder paths stay off Supabase.

- Switchboard Web: add a reusable host-enforced Direct Tailscale confirmation gate for dangerous Web actions (one-time short-lived tokens bound to session, action, and target; refused over Supabase and inaccessible to agents), plus Direct-only Add project (safe folder browser refusing protected folders), Delete project (archives active chats while keeping files on disk), and manual full-access launch for narrow-access-blocked handoff plan steps.

- Switchboard Web: show model refusals in chat, stop running cross-reviews (including reviewer stages), retry stalled turns safely without auto-resending, manage "Continue after limit reset" (enable, cancel, hide), stop background tasks and coding workers (with on-demand coding worker details and stop without an active chat turn), toggle automatic long-turn summaries, display dismissible Mac host errors/warnings and `syspolicyd` health alerts, and show known Mac unreachable reasons (sleep, shutdown, paused, Direct/server errors).

- Add Direct Tailscale read-only file, diff, and signed media previews (`DirectFilePreviewHandler` with canonical root containment, `.git`/secret exclusions, hardened git diff, and `Range`/`206` signed media streaming), the `DirectFileDrawer` slide-over reusing the `MessageImages` lightbox, and the MacBook ↔ Mac Studio Tailscale setup guide (`docs/macbook-mac-studio-setup.md`).

- Switchboard starts its host services at launch without waiting for the main window (`--no-window` launches without one on macOS 15 and later), always restores remote access that was left on, and always keeps the Mac awake on external power; the launch toggles and the sleep setting are gone.

- Add Direct Tailscale Web dev-server strip (`DevServersStrip` with `<=3` pills, `+N` overflow, fallback conflict tooltips, `cap_queued`, 1-click browser link, offline Bridge setup/SCP/`ssh -L` fallback, and version mismatch states), synchronous mapped `localhost` preview links, Bridge-relayed Terminal and Remote-SSH editor actions (VS Code/Cursor/Zed) with 3 s timeout fallback links, and Direct Tailscale settings with Chromium & WebKit E2E coverage.

- Add MacBook Bridge SSH terminal launcher (zero-AppleScript per-terminal launch, fish-safe base64 remote `cd`, Bridge-managed `known_hosts`, and coded SSH preflight), safe `switchboard://` URL routing with pair confirmation, and multi-browser Bridge relay (`/api/v1/bridge/link`, `/api/v1/bridge/open` with 3 s ack, `/api/v1/bridge/download`, and scoped `bridge.tunnels` forwarding).

- Add Direct Tailscale dev-server discovery, hardened Bridge-only preview tunneling (`/api/preview/tunnel`, `/api/v1/preview/ensure`, `/api/v1/preview/approve-port`, `/api/v1/preview/stop-dev-server`), and the `SwitchboardBridge.app` MacBook menu-bar helper with 3-layer dual-stack port conflict fallback, 16-port FIFO cap, reverse-conflict port release, fail-closed local UID socket verification, and RU/EN UI.

- Add full Switchboard Web parity over Direct Tailscale: `RemoteSnapshotProfile` (leaving Supabase caps and host-path exclusion untouched), `DirectRemoteEnvelope` & delta history, 4 MiB chunked Direct attachment uploads and 60 s signed original downloads, per-tab `/api/v1/events` live text, detail RPCs, dictation, and `1012` restart indicator, plus `RemoteTransport` / `DirectTailscaleTransport` with zero Supabase calls and a new-build reload banner.

- Add Mac Studio Direct Tailscale Remote server, origin-bound dual-factor Web auth & Bridge mutual-HMAC verification, supervised `tailscale serve` management with Funnel refusal and port-conflict prompts, RU/EN Direct Tailscale Settings panel, and 0 ms `<meta>` Direct boot with `#/pair` shell in Switchboard Web.

- Fix `switchboard_user_chrome_release` (`close: true`) hanging and disconnecting the paired Chrome profile when closing an agent-created tab with a `beforeunload` ("Leave site?") dialog by accepting only `beforeunload` dialogs via CDP while closing that tab.

- Switchboard Web: Overview is now the home button at the top of the sidebar, next to the button that hides the sidebar; Archive, Usage & limits and Settings are one row of icons; chat search opens with Cmd+K in a wide window; New chat is the last button of a project row; and the thinking, actions and plan of a turn stand one under another.

- Made `switchboard-chat:` links in Switchboard Web (UUID, `web:`, and `mobile:`) clickable for archived chats, loading and opening them on demand without manual unarchiving and showing an unavailable status when a link cannot be opened.

- Recover handoff plan auto-advance when a step completes and stages the next step, even if the turn-end event is missed or interrupted by a provider server disconnect or restart.

- Overview no longer shows "A plan is paused after an unexpected restart" for a plan that has finished, was closed or is not paused any more.

- Web: incident cards in Overview have a Dismiss button, as on the Mac.

- Display open structured backlog items (title, project/section, readiness status, effort, and summary) as filterable cards on Web Overview via the remote snapshot.

- Persist and display exact timestamps on every chat message in Web UI (user messages, intermediate agent stage messages, and final replies) across snapshots, live streaming, and full web message history.

- Add on-demand full chat history and turn details to Switchboard Web: scrolling up loads earlier messages from the Mac while keeping the scroll position, restores answer timestamps and durations across full history, and lets you expand Thinking, "Actions · N", action details, paged command output, and per-turn agent plans on demand over the live channel with secret redaction, 32 KiB packet limits, and clear offline notices without storing extra transcript data in the cloud database.

- Add chat context usage, compaction, new-chat nudge, and default model settings to Switchboard Web: show host-computed context percentage, token/cache breakdown, an inline auto-compaction warning with a duplicate-safe Compact button (refused while running), the high-context new-chat suggestion strip, transcript compaction dividers, and per-project or global default model actions in the model menu.

- Unify handoff and multi-step plan cards in Switchboard Web and expand Overview, Project, and Decisions: launch from collapsed handoff cards, see previous-step summary/notes during countdown, open created chats and source/child handoff links, open step chats, repair stuck steps, skip/return steps, inspect and dequeue queued plans, close plans, group "In progress" by project with plan progress chips, resolve autonomy events, view recently resolved items, copy chat links from Overview cards, load full project card bodies and backlog source text/files on demand, hide failure incidents, and replace the in-card coordinator prompt with "Discuss in new chat".

- Bring the Web sidebar closer to the Mac: projects show the Git branch, a missing folder and background work and can be hidden or returned to the list, chats show their agent and why they wait, `Show more` loads the older chats of a project, wide windows get Back and Forward buttons, and `switchboard-chat:` links open old and archived chats from any chat.

- Add Mac-parity chat menu and Archive page to Switchboard Web: archive any idle chat, permanently delete chats behind confirmation (refused while working, never auto-retried on uncertain outcome), mark waiting chats as Resolved or Not relevant, remove "Don't answer for me" from the Web chat menu, and browse, filter, search (via the Mac index on demand), read without restoring, or send a message to auto-restore archived chats.

- Improve the Web composer and Mac host: per-chat unsent drafts survive reloads and clear only after a confirmed send, `/` opens the project's skills on demand, photos place numbered markers in the text, any ordinary file up to 128 MB can be attached once the new cloud migration is applied, the verify build switch is hidden in Web, and a new chat explains when the agent refuses the selected role.

- Format answers on the Web as on the Mac: copy a section, a quote, a table (Markdown or TSV) or only the commands of a shell block, open text diagrams unwrapped, read drawn tables as real tables, and expand the list of sources.

- Fix Switchboard Web cutting queued messages longer than 500 characters when you edit them: the editor now loads the full text from the Mac, which refuses edits made from a cut or outdated text. The Web queue also lists every message and adds Resume, Send now, Send all now, and Interrupt and send all.

- Add nightly local and encrypted S3/Cloudflare R2 SQLite backups for all four Switchboard databases (`metadata.sqlite`, `chat-index.sqlite`, `capability-ledger.sqlite`, `autonomy-ledger.sqlite`) with 5 daily + 2 weekly retention, AES-256-GCM host-Keychain encryption, SigV4 upload/rotation, `--backup-*` CLI commands, and Web Settings status/controls.

- Fix the Web image viewer opening the wrong picture in chats with more than 16 images: a click now opens the clicked image, and the gallery steps through all of them.

- Check the web client in a real browser on every push: Playwright opens Overview, chats, decisions and settings on phone and desktop screens and fails on console errors, sideways scrolling or broken buttons.

- Remove duplicate legacy Self-Healing delivery code from `AutonomySelfHealingEngine` and the temporary `unifiedSelfHealing` rollout flag so all incident repairs run through `AutonomyBacklogExecutor` while preserving P0/P1 priority, non-delivery incident dispatch, and stalled-task cleanup.

- Repair serious (P0/P1) incidents through the same verified delivery as backlog tasks and before them, mark these repairs with a Self-healing badge and urgent notices when they need your decision, and check this order with the new `self_healing_priority` self-check scenario.

- Add `run_autonomy_self_check` for Developer and Operator chats in the Switchboard project: it runs the green, yellow and red autonomous delivery scenarios of the installed build in a temporary data folder, without model tokens, and reports each step.

- Speed up autonomous delivery: Web-only and text changes publish before waiting Mac builds and defer with a visible reason and deadline while a staged build holds their branch, independent reviews run in parallel (`maxConcurrentReviews`), backlog restarts keep 8 minutes of distance and 3 minutes of observation, and trouble after several recent installations stops autonomy and asks the user instead of blaming one build.

- Replace cold `/tmp` autonomous verification checkouts with a `maxVerifySlots` pool of fixed-path isolated verify slots (`2` on high-tier Macs, `1` on low/medium) using `flock` leasing, in-place diff sync preserving mtimes/inodes, `-j <effectiveBuildJobs>`, mandatory `.build` wipe after any failure, and clean `Web/node_modules` symlink cleanup.

- Switch `guides/permissions/protected-paths.json` to `schemaVersion: 2` (Red/Yellow/Green zones), keeping security, enforcement, verification, `scripts/**`, `**/AppEntry.swift`, and `**/AppStore.swift` in Red, routing `**/Autonomy*.swift`, provider adapters, and coordinator/handoff orchestration to Yellow, and opening `Web/**`, `Models.swift`, `MobileRemote.swift`, and regular UI/tests to Green.

- Add a 3-zone protected-paths policy engine (`AutonomyPathZonePolicy`, backward-compatible with `schemaVersion: 1` and ready for `schemaVersion: 2` Red/Yellow/Green) with Red prompt injection, separate 1-retry post-turn Red recovery, Yellow `branchReady` routing with a 6-branch cap and `rebaseConflict` handling, and RU/EN Web Overview cards showing structured zone reasons, matched files, and safe diff links.

- Wake unpaused chat queues on agent connect/auth (retrying deferred connects after busy turns while preserving paused/uncertain turns), publish explicit `queueWaitReasonCode` hints with 60 s alerts and Web Retry/Clear actions, mark/archive chats atomically on backlog clone deletion, and handle `worktreeMissing` chats without swallowing messages via safe Archive and New Chat recovery actions.

- Fix Switchboard Web showing "The chat is starting on the Mac" forever: a new chat that already replied now appears even when its updates were lost, and one that was archived or closed says so.

- `/cross-review` reviewers can now check a plan against the project: they run inside the external boundary with read-only project files (Claude, Antigravity) and `list_backlog`, or without tools when the boundary is unavailable, and also check that plan steps are cohesive vertical slices against a wider checklist; a layout guard keeps `ViewThatFits` away from cards that hold state.

- Verification runs independent checks in parallel, and `verify-project.py submit-commits --range <base>..<tip>` verifies a stack of commits in one batch and publishes each as its own commit.

- Removed the "Remove the chat's worktree?" confirmation alert on chat archive and delete, so worktree chats never open a blocking macOS modal; the worktree and its branch stay on disk.

- Added Bors-style release train batching (`train-run`, `--commit-message` opt-in with `--solo` opt-out) and automated culprit finding (infra/flake/base-health checks, fast-path eviction, parallel 2-slot binary split, and mandatory final combined verification on `HEAD`) in the verification queue (SQLite schema v3 with fail-fast version gate).

- Enabled autonomous backlog deployment trains (`Owner.backlogTrain`) that group up to `maxBatchSize` compatible Switchboard branches into one build and one restart, with single out-of-process watchdog rollback (`reverted`) or critical Overview escalation (`escalated`) on soak failure, and raised `maxPendingBranchReady` to 6 on high-tier Macs (4 medium, 2 low).

- Added persistent train watchdog wakeups, idempotent per-outcome wake markers, multi-owner release slots, and compact RU/EN train status rows in the Mac verification window and Web Overview (390px-safe with unknown-status fallback).

- Needs attention (Mac and Web) now lists only autonomy events that need your decision; stopped queues, failed routines and other operational events stay under Done and in the coordinator's state. Autonomous backlog runs that change protected files are no longer quarantined; links, submodules, mode changes and secret files still are.
- Fix autonomous verification `verify-scripts` extraction to include `ChatDirectoryRuntime/host_locks.py` and `host_resources.py` when present in the base commit.

- Web: add expandable detailed view for handoff plan steps with prompts, acceptance criteria, project, role, worktree flag, and Expand all / Collapse all controls.

- Web chat: show always-visible message and reply timestamps (with duration) plus live turn elapsed time, last-activity timestamp, and quiet/stalled indicators.

- Web: keep the composer role badge and model picker on one row in narrow windows, truncating long labels instead of wrapping.

- Web: track UI clicks, navigation flows, and quick-back friction over a non-blocking telemetry path for `query_ui_actions(surface="web")` parity with macOS.
- Fixed Needs Attention quarantined run actions: **Fix & Merge with Agent** now launches a takeover chat in the checkout with an auto-sent prompt, logs UI actions, and surfaces errors clearly, and **Launch Manually (Full Access)** prefills the composer with full branch, worktree, commit, and quarantine context.
- Prevent `AutonomyBacklogExecutor` from starving queued and active plans waiting in `queuedCapacityWait` by resetting expired slot reservations while no slot is free and waking the plan queue whenever a backlog run, check, or review frees a slot.
- Switchboard Web: assign and toggle Mail and connectors (Gmail) and My Chrome directly from the role menu in existing and new chat composers, mirroring Mac settings.
- Web: links to local videos (MP4, M4V, MOV, WebM up to 40 MB) in a chat, including the Coordinator, open in the same in-page viewer as images, with a poster, player controls and a download button; close it with the button, Escape or a click on the backdrop. Requires the `202612290001_remote_video.sql` cloud migration.
- Web: the image and video viewer now blurs the page behind it.
- Web chat: ordered list numbers with two or more digits are no longer cut off at the left edge.
- Web: the agent's plan is now shown in the chat as a collapsible checklist with its progress and the current step, live while the agent works and after it stops, on phone and desktop.
- Block archiving chats that hold a verification release slot or waitlist entry and clean up orphaned waitlist entries immediately.
- Surface conflicting dirty files, already-published files, and stale `changelog.d/` fragments when `verify-project.py publish` cannot fast-forward local `main`, and add `verify-project.py sync-local` for safe recovery.
- Web: persist per-project new-chat composer drafts in `localStorage` across sidebar navigation, tab switches, and page reloads until cleared or sent.

- Add hardware-tiered dynamic host resource configuration (`~/Library/Caches/Switchboard/host-resources.json`, `SavedState` mirror, atomic `host_resources.py` CLI) and unified build slot-pool locking (`host_locks.py`) so high-RAM Macs scale up to 6 autonomous workers and 3 concurrent heavy builds without new Settings UI controls.

- Replace hardcoded 16 GB / 2-job limits across `project_diagnostics`, `verify-project.py`, `swift-task.py`, `AutonomyLaunchGate`, backlog grooming, and parallel per-project backlog checks with slot-pool, external-CPU, memory-pressure, and free-disk gating; isolate `UserDefaults.standard` in tests and use neutral primary/built-in display wording in Main Window settings.

- Web: added a read-only Usage & limits page (`#/limits`) showing Mac account limits for all installed providers (Codex, Claude Code, Antigravity) with per-provider and refresh-all controls on desktop and mobile.

- Agents now close their browser when done: they can quit their own chat's Chrome for Testing with leftover or parked tabs, close a parked tab nobody needs, and blank browsers waiting to quit no longer block a new one at the browser limit.
- Show live sub-agents and running background tasks in Switchboard Web chats with on-demand transcripts and output.
- Web: render inline local Markdown images (`![alt](/path)` and `file://`) and clickable local image file links safely from the Mac host (scoped to the chat's allowed project roots), and upgrade the in-page image gallery lightbox to macOS parity.
- Web Overview: add autonomy blocker and delivery fallback banners, plain-language autonomous backlog run statuses with failure details and checkout status, overflow menus for secondary actions, and concrete turn-triage questions/quick-reply options/Dismiss on "Waits for your reply" cards.
- Web mobile: keep chat transcript scroll position anchored when scrolling up from the latest message, and open the sidebar drawer immediately on back swipe from a chat.
- Added a separate Hide/Show action on handoff cards on Mac and Web (synced across devices) while Dismiss continues to decline the proposal.
- Host health alert: detect `syspolicyd` crash loops (3+ reports in 1 hour), notify on Mac and phone with the last launched test fixture, and pause new builds and test runs without restarting system processes.
- Move blocking macOS Keychain reads and writes off the main thread and `MailBroker` actor so Keychain password prompts no longer freeze unrelated chats or Coordinator.
- Add a configurable global routing rule in General Settings to route visual, image, and UI design/redesign tasks to Claude across all projects.
- Automatically resume chats after an app restart when their coding worker start was refused due to the pending restart, preserve handoff plan Auto-advance across planned restarts, and align `create_handoff_plan` tool copy with default `auto_advance` on coordinator-launched plans.
- Import cookies only: the window now names the real reason when Chrome profiles cannot be loaded (macOS denied access, the profile list is missing or damaged), and a problem with the chat's saved browser data no longer hides the Chrome profile list.
- Web settings: add an on/off switch for the WebRemarq design feedback overlay in Tools (persisted per browser, synced with `?remarq=1`/`?remarq=0`, and preserving saved annotations).

- Fix Node 24 `SIGABRT` in `AutonomyVerificationRunner` under `nono` by piping stdout/stderr into `output.log` instead of passing an ungranted log file descriptor, and classify verification environment crashes separately from `testsFailed` without burning worker attempts or looping.

- Surface predicted and actual protected-path files with lock indicators and one-click "Run via Coordinator" in Backlog Decisions and Overview, route protected-path tasks before quarantine, and prevent automatic or accidental retries of `protectedPathViolation` runs while item and policy are unchanged.

- Fixed phone and web access staying off until a manual restart after an expired token, a locked Keychain or a failed launch, and My Chrome staying disconnected after a Mac or Switchboard restart; one click on Reconnect in the extension popup is now enough. Update the extension files in Settings > Browser > My Chrome and reload the extension in Chrome.
- Fixed autonomous backlog runs stalling behind unreviewed branches: waiting branches no longer deadlock unpredicted items, auto-reconcile ignores folded `changelog.d/` fragments when detecting landed changes, and the executor now logs per-item gate decisions.
- Documented Phase 1 Web UX inventory of all 12 current phone and browser screens, user workflows, redesign decisions, and 23 PNG screenshots (`media/web-inventory/`) in `design/WEB_UX_INVENTORY.md`.
- Overview coordinator: requested tasks and plans are now launched automatically in the same turn by default (unless you ask only to prepare or show a card), and launches requested while a Switchboard restart is pending are queued and started once after the restart.
- Web: you can now start a new Coordinator conversation and send its first message from Overview or the Coordinator chat header, on phone and desktop.
- Fixed `Verify & Publish` failing with `command_failed`; in full-cycle mode, changes to texts and media in Switchboard and verified branches of other projects are now delivered by themselves, an agent gets the remaining attempts to repair merge conflicts and failed builds, and errors are told in plain words.
- Web: a page opened while a new version is being deployed no longer stays without styles; it reloads itself once.
- Web Overview: the labels of backlog cards follow the language of the site instead of the language of the Mac app, and an unverified branch has a warning label instead of a green one.
- Fixed My Chrome refusing every tab command with `invalid_request` in chats started on the Web: the extension now accepts their chat IDs. Update the extension files in Settings > Browser > My Chrome and reload the extension in Chrome.
- Redesigned the Web Overview: category tiles open pages of cards that show the question and its answers, longer categories are reviewed one by one beside the chat of the card, backlog decisions and branches to merge can be handled from the Web, the coordinator panel can be hidden, finished handoff plans leave the chat, and the sidebar lists active projects first.
- Web: opening the site with `?remarq=1` adds a WebRemarq toolbar to mark interface elements by click or Russian voice comments and copy the report for an agent; `?remarq=0` turns it off.
- Fixed `Plan deliverables` flooding Waiting for you / Decisions: deliverables are now informational only (never `needsAttention`), legacy backfilled rows are cleaned up on launch, extraction is restricted to genuine user-facing media/documents and explicitly declared reports without backfilling historical plans, and both Mac and Web provide Dismiss / Clear all controls.
- Fixed the app freezing when "Review one by one" opened on an Overview category with autonomous run cards.
- An autonomous branch whose files changed after its check is now checked and reviewed again by itself instead of asking you to look at the files.

- Redesigned the Mac Overview: category tiles with counts open pages of at most seven cards, longer categories are reviewed one by one in a sheet, and the stacked lists of problems, auto-ready items, duplicate titles, autonomous runs and autonomy events are gone from the home page. Autonomous run cards show one primary action with the rest under "…", and "Branches to merge" can deliver all ready branches at once.

- Automatically reconcile and clear non-active Autonomous Backlog Run cards on app startup, when viewing runs, and during periodic sweeps once their backlog item is closed or their branch/changes have been merged into `main`, safely cleaning up clean/merged checkouts while preserving active runs and open unmerged work.

- Render Mermaid diagram code blocks visually in Mac and Web chat transcripts using bundled Mermaid JS, with source toggle, copy, zoom/expand controls, raw streaming view, and syntax error notices.

- Local UI action and UX friction tracking across Mac and Web (`ui-actions.sqlite`, 30-day auto-rotation, stable screen/element IDs and timestamps, no message contents or secrets), plus the read-only `query_ui_actions` MCP tool (`summary`, `events`, and `flows` modes) for on-demand workflow analysis.

- Opt-in local cross-agent semantic memory powered by `huggingface/funes` (off by default, SHA-256-pinned binary + offline model cache, strict per-project scope isolation defaulting to `isolated`, read-only Overview coordinator access to `personal`, background heavy-task-aware indexing, Settings UI, and the read-only `switchboard_memory` Channel 3 MCP server across Claude Code, Codex, and Antigravity).

- Autonomy backlog grooming and inline Decisions modal discussions now always generate summaries, questions, options, and coordinator replies in Russian while keeping technical identifiers and `wiki/backlog.md` entries in English.

- Decisions modal: automatically clean up stale backlog decision cards on modal open and during periodic coordinator sweeps, and dismiss the modal with Escape or by clicking outside on the dimmed backdrop.

- Surface user-facing media and document deliverables (videos, images, audio, and reports) from completed handoff plan steps directly in Overview and plan summaries with inline previews and quick-open actions while still auto-archiving completed step chats.

- Fixed a crash when starting voice dictation after granting microphone access on a Mac without an audio input device (such as a Mac Studio without a connected microphone): Switchboard now verifies that a real input device and non-zero hardware input format exist before installing an `AVAudioEngine` tap and shows the unavailable-microphone notice instead of throwing an uncaught Objective-C exception.

- Added an image gallery: images an agent links to show as previews under the answer, inside Markdown tables and in documents, and open in one viewer with a filmstrip, zoom, 1:1 and copy.

- Added keyboard control of the image viewer: `⌘Y` opens the chat's latest images, arrows, Home and End step, `+`, `−`, `0` and `1` zoom, Shift+arrows pan, `⌘C` copies, Esc or Space closes.

- Fixed embedded images that stayed a text link until the message was drawn again, and Overview coordinator images that opened in Preview.

- Web: several images of a message show as a grid and open in one viewer with arrows, swipe, pinch zoom and a filmstrip.

- Redesigned Switchboard Web for phone and desktop: compact non-blocking `HandoffCard` and `HandoffPlanCard` pills with bottom-sheet/modal editors, collapsible `ApprovalCard` and `QuestionCard` dock cards, long-chat scroll-jump fix, explicit project picker in New Chat, clean active chat without noisy elapsed timers, Overview as the default landing screen with a compact project dropdown, focused 1-at-a-time Decisions modal, embedded Overview Coordinator chat, 0-token sidebar search (`⌘K`), and a dedicated Settings view.

- Autonomous backlog pipeline: verify and publish Web-only changes via `verify-project.py` (`needs_live: false`, no macOS restart) with read-only `Web/node_modules` lockfile validation, TS test-weakening checks, clone ancestor exclusion in `accessProject`, 30s startup connect timeout, debounced limit-refresh reconcile, full circuit-breaker wakeups, and `AutoArchive` backlog chat shielding.

- Stopped repeated macOS Keychain prompts for the mail password and the browser sign-in import key: Switchboard now checks that these items exist without reading them at launch or when a chat starts, and reads them only for mail work or a sign-in import.

- Preserved the Mobile Remote Supabase session when token refresh fails with a proven local pre-send network error (such as offline or DNS failure) so reconnection resumes automatically when network returns, logged sanitized enable failures, added a re-auth hint in Phone & web settings, and surfaced a sidebar footer warning button that opens Mobile Remote settings when remote access is stuck or signed out.

- Completed Stages 5–6 of the autonomous backlog pipeline: lifted the temporary host `fullCycle` cap, made `release_slot` non-blocking during `awaitingWindow` with 5-minute soak heartbeat renewal, overwrite guards, 60 s installing timeout, and `slot_displaced` handling; added atomic `.restartIssued` recovery with `bootSessionID`/`issuedUptime` and `cancel-<nonce>` watchdog cancellation; enabled host `AutonomyGit.remoteMain` via Apple-signed `osxkeychain` with a 15 s timeout and `RemoteMainResult` backoff; added preset preflight (`apple-signing`/`github`/`node`) and bounded auto-retry for transient `installedUnpublished` and `publishedClosePending`; unified causal soak blame (`AutonomyDeploymentCoordinator.blamedIncident`) with 0-turn `worksAfterStart()` verification; made `AutonomyIdleWindow` daytime activity/slot-contention waits return to `branchReady` up to 24 h without burning `windowFailureAttempts`; restricted `super-wiki` hash adoption to the run's own `pendingAppliedContentHash`; and preserved `autoAdvanceEnabled` across planned restarts (`<= 600 s`) at clean step boundaries via `planQueue`.

- Hardened Stages 0–4 of the autonomous backlog pipeline: released conflict locks on cancelled and quarantined runs once their worker is no longer alive (with a 60s grace window), normalized task `effort` (`light`/`medium`/`heavy` to `low`/`medium`/`high`) across backlog launch and dispatch without affecting ordinary chat pickers, enforced Switchboard `protected-paths.json` in grooming (`specVersion` 2 local re-check and rate-limited re-grooming) with a host-only "Protected files" tag and "Run via Coordinator" action in Overview Decisions, reserved bounded 90s capacity for ready queued plans while removing `userHoldEnd` from isolated backlog clones, added a temporary `hostFullCycleCap` keeping host Switchboard runs at `branchOnly` until Stages 5–6 fixes land, and improved Stage 3–4 verification and independent review (Sources-only test filter fallback, full-output XCTest/Swift Testing check before 8 KB tail truncation, `countHeavyTasks` without `swiftc`, `differingLists` spin-loop fix with >10m Overview alert, added-line-only secret scanning and fewer test/localization false positives, persisted redacted review state, hour-before-day review cap, 180s independent-only failover, backlog-feature review prompt, and unreviewed merge/install confirmation dialog with >24h reminder).

- Fixed repeated macOS Keychain prompts when an agent runs `git push`, `git fetch` or `git ls-remote` on `github.com` with Homebrew git: Switchboard now uses the Apple-signed credential helper, which macOS trusts without asking.

- Prevented archiving autonomous backlog and incident chats from triggering the manual "Remove the chat's worktree?" alert, and hardened pending app restarts (`AppRestartController`) to dismiss non-destructive worktree/alert sheets before termination, surface any remaining open modal dialog in restart blockers, and keep mobile Web restart status accurate instead of stalling on `waits for: nothing` when `NSApplication.terminate` is blocked.

- Increased the per-project autonomous backlog unreviewed-branch cap (`maximumUnreviewed` / `tooManyUnreviewed`) from `5` to `15` so autonomous queues can continue running while quarantined or finished branches await review.

- Fixed autonomous SwiftPM verification failing offline when cloning `Package.resolved` dependencies (`AutonomyVerificationRunner` now passes `--force-resolved-versions`, `--disable-index-store`, and macro sandbox flags, and seeds a local cache from `.build/repositories` when needed) and stopped unmergeable quarantined backlog runs (`protectedPathViolation`, `cloneTampered`, `unsafeFiles`) from holding a project-wide conflict lock that paused the rest of the project's backlog queue.

- Fixed autonomous backlog execution dropping hub-inbox `[ready]` decisions after the hub applied their appended answers: `backlog.py` now returns the expected post-apply `content_hash` so user confirmations survive exact inbox application, and Overview surfaces stale-hash or unconfirmed `[ready]` backlog items with a one-click Confirm / Confirm Again action.

- Fixed Switchboard UI freezes when inspecting an active Antigravity coding worker and expanding file read/edit rows: replaced nested raw `ScrollView`s with width-cached `BoundedVerticalScroll`, cached coding-worker timeline blocks, removed animated re-layout loops in `SubagentTimelineView`, and avoided transient Quick Look instantiation while code/Markdown previews load asynchronously.

- Overview decisions now open in a focused review: one compact banner replaces the stacked cards, and a sheet shows one decision at a time with formatted text, selectable answers, and questions to the coordinator. Plans paused by a crash and incidents that need you join the same queue with resume, retry and revert actions, and backlog items that need no decision (`[ready]` without questions, unresearched `[raw]`, or already in progress) no longer appear.

- Fixed My Chrome `open` failing with `tab_group_failed` when a Chrome PWA window (such as YouTube Music) is focused or is the only open window: the extension now always targets a `normal` Chrome window (creating one in the background if none exists) and closes the newly created tab immediately if grouping still fails so no orphan unleased tabs are left behind.

- Cleared stale needs-attention highlights on scheduled-job chats once follow-up turns finish cleanly without blockers or pending prompts and the user reads the response, and added a "Resolved" action for important-message chats in the sidebar menu.

- Fixed app freezes with many chats: open access requests are matched to chats in one pass, capped cards are measured once per width during layout, and the app state is saved at most about once per second instead of up to five times.

- Fixed Overview coordinator chat panel shifting downward and clipping the bottom half of the message composer off-screen when opened while top chrome (tabs or autonomy incidents) is shown; Overview now bounds its top chrome, scrolling page, and coordinator panel inside the visible window height.

- A chat turn that stays silent for 12 minutes no longer hangs unnoticed: Switchboard completes it when its process is gone but the final reply is stored (handoff plans continue), marks it failed when there is no reply, and alerts you once on the Mac, in Overview and by push when the agent still runs; nothing is retried automatically.

- Fixed an `AutonomyBacklogExecutor` teardown crash where an active post-restart observation (`soakTask`) retained the executor across `Task.sleep`, allowing it to outlive `WorkspaceModel` and crash on `unowned let model` when the timer fired; the sleep now runs before capturing `self` strongly and `AutonomyBacklogExecutor.deinit` cancels pending background timers and watchers.

- Coding worker OAuth pre-spawn check: before launching a Claude coding worker under the external boundary, Switchboard verifies that the `ClaudeHome` OAuth token covers `timeoutSeconds + 5 min`, proactively refreshes it on the host with an atomic Keychain update when expiring, and fails early with an auth error if refresh fails instead of running until mid-turn expiry.

- Release verification queue: the full native test suite now needs a build/toolchain change or an explicit reason, a third submission after two consecutive failed batches on the same base is refused without an override, and web checks use a validated copy of the installed `Web/node_modules`, checked before the Swift build.

- Coding worker & verification workflow: added `scripts/swift-task.py test --build-only` (with `--target` and clean process-group `SIGTERM` teardown), proportional ×1.5 timeout scaling (up to 1800s) for `high` effort or expanded `max_turns`, `remaining_target_files` in timeout/max-turn wakeups, a pending-restart launch guard, `.authError` classification for refused `oauth_token_refresh` with full process-tree `SIGKILL` timeout escalation, and streamlined coding-worker guidance while trimming `AGENTS.md`.

- Added race-safe 5-minute idle chat takeover for open reversible text questions: combines macOS system idle, Switchboard UI activity, and 30-second Web/mobile focus and typing heartbeats; respects fresh drafts (< 30 min), never touches `PendingAction`/`SettingsProposal`/`BrowserAssist`, verifies state via compare-and-send before delivery, persists verdicts in `takeover_triages`, shows a "Coordinator auto-reply" badge and per-chat "Don't answer for me" opt-out toggle on Mac and Web, logs to an archived `Reader` `.takeoverAudit` chat linked from Overview, and escalates irreversible questions or anti-loop limits to Decisions.

- Failed coordinator and plan chats now get a 2-phase tool-less wakeup triage (default `claude-sonnet-5-6` with allowed-provider fallbacks, 3-minute timeout, templated verdicts only) logged to an excluded auto-archived `Reader` audit chat linked from Overview on Mac and Web, and clear `light` backlog items groomed after enablement auto-promote to `ready` (5/project/day cap, real `git diff` <= 5 files and protected-path re-check before merge/deploy) with an Overview "Auto-ready" section and 1-click Cancel on Mac and Web.

- Overview on the Mac and the web lists autonomy events (stopped queued plans, failed routines, finished work) with links to their chats and counts those that need your decision, and the coordinator can queue a plan after a chat, put it at the back of the queue and read what the app works on now.

- The Overview coordinator and `Developer`/`Operator` chats can read the remaining limits of your connected agents with the new `get_account_limits` tool (no email or account data), and Switchboard now refreshes limits every 15 minutes in the background.

- The Overview coordinator now runs a plan to its end when you ask it to launch or queue one (say "step by step" for one step at a time) and brings back step cards you closed; work without you leaves 10% of each limit instead of 20%, remembers a low limit until it resets, starts at most 3 tasks per agent while limits are unknown (new switch in Settings), and has higher launch budgets.

- Handoff plans keep auto-advance through a planned Switchboard restart; after an unexpected crash, Overview shows an incident for each paused plan with a "Resume plan" button, and `queue_plan` now reports the requested auto-advance correctly.

- Overview: added consistent smooth expand and collapse animations across all collapsible lists and disclosures (project tiles, "Done in the last hour", project page "Show all done" chats, active and archived plans, build queue, and project card text/action forms), respecting Reduce Motion.

- Overview and handoff plans: cleanly completed plan step chats are now automatically marked read and archived when their handoff plan finishes, while step chats with unresolved errors or open questions stay unread and unarchived.

- Fixed a release verification queue race where a queued chat woken just before a pending app restart could remain stranded idle after `restart_pending` cleared: pre-restart wake tokens are now invalidated across pending restarts and process restarts, reserved slot TTL pauses during pending restarts, and an idle reserved holder gets a grace-window re-wake and emits an `AutonomyIncidentIntake` incident if it still fails to claim.

- Plan drafting and `/cross-review` now enforce a five-gate planning checklist (working end-to-end delivery without unjustified wait-for-data pauses, five user scenarios, waiting-state exits for stateful flows, UX/Web sanity checks, and lightweight blast-radius/live verification), and agents avoid proposing data-gathering pauses when a safe default works.

- With the project autonomy "Full cycle", Switchboard also installs and publishes its own finished backlog items: it restarts when you are away, watches the new build for 10 minutes and then publishes it; if something goes wrong after the installation, Overview offers Retry Publish and Revert to Previous Build.

- With the project autonomy "Work on branches", Switchboard does the backlog items you confirmed as `ready` by itself, each in an isolated shallow clone: Overview shows what works or waits and why, merges or publishes a finished branch with one click, and keeps stopped work for a retry, a manual launch or removal; project settings hold the check command, shared files and protected files.

- Groundwork for backlog tasks that run without you: a narrow role that cannot push or sign, rules for which tasks may run at the same time, and a durable record that keeps a finished task from running twice.

- With autonomy on for a project (new choice in Project settings, Overview), an isolated model without tools prepares its `raw` backlog items without changing files, and Overview lists the items that wait for you, with one-click Ready, Defer, Waiting external and Reply in Coordinator.

- Backlog items now have five open statuses (`raw`, `needs_decision`, `waiting_external`, `ready`, `deferred`), agents can change a status or add details with the new `update_backlog_item` tool, which refuses changed or ambiguous items, and only you can move an item from `needs_decision` to `ready`.

- The Overview coordinator can now queue a plan behind another one at your request ("start B after A"): Switchboard starts it by itself when the first plan ends well, one plan at a time in a project and also after a restart, waits out a low limit or busy agents, and tells you once in the coordinator chat and the attention badge when a queued plan cannot start; the plan and Overview show "Queued" with "Remove from queue" and "Launch now manually".

- `Switchboard.app` now declares `LSApplicationCategoryType` (`public.app-category.developer-tools`) in its `Info.plist` so macOS Screen Time categorizes it under Developer Tools.

- Claude coding worker git attribution now counts Bash/script edits inside the worker's requested `files` scope as worker changes instead of `other_changed_during_run`, allowing parent chats to skip redundant test runs (including full `zsh scripts/test.sh`) before `verify-project.py`.

- The Overview coordinator can now launch tasks in projects with Keychain secrets: the chat runs without them, outside folders, `.env` files and the browser, the reply says what is missing, and a step that needed one of them stops its plan with a "Launch manually with full access" button; it can also bring back a plan step whose card you closed when you ask for it, Settings limit autonomous agents to 1-3 at once, and automatic plan steps have their own budget (20 an hour, 80 a day).

- Antigravity chats that reach 250k context tokens after a completed Claude coding worker run now show a dismissible strip suggesting a fresh chat for the next task.

- Antigravity chats can now choose the effort of a Claude coding worker run (`run_coding_worker` `effort`, at most one level above the project setting, with `effort_clamped_from` in the report), worker reports to the chat are always in English, `get_project_settings` shows the resolved `coding_worker` settings, and `usage_summary` counts verification results, capped and timed-out runs, changed files and refused calls.

- Claude coding worker (`run_coding_worker`) now accepts longer `decisions`/`constraints` items (up to 6,000 characters), optional `spec` and `spec_path` fields (pre-validated before launching the CLI), non-blocking warnings above 20 files, atomic rejection logging, 3-way git diff attribution (`worker_changed_files`, `other_changed_during_run`, `preexisting_dirty_files`), adaptive Bash timeouts, and strict verification tracking (`verification_status` and redacted `last_command_tail` on failure or timeout).

- Opt-in live self-healing for Switchboard (`off` / `shadow` / `live` in Settings, with Overview status and Retry Publish / Revert controls for unpublished builds): runs a narrow `autonomy-fix-worker`, verifies fixes in three separate `nono` stages with independent evaluation, restarts via the Watchdog in idle windows, and publishes only after a 10-minute post-restart soak.

- Settings can install the watchdog, a separate script that will take back a build made by Switchboard itself, with the previous build and data, when that build does not start; ordinary restarts work as before, and automatic repair is still not available.

- New opt-in shadow mode (off by default, next to Autonomy in Settings): an isolated model without tools names the likely cause of the problems listed in Overview, within 6 an hour and 24 a day and only with 20% of the limit left, trying Antigravity, Codex and Claude in an order you can change; it changes and starts nothing, and automatic repair is not available yet.

- Overview now lists problems Switchboard noticed in its own work (stalled background tasks, stuck or failed turns, failed scheduled tasks and builds, repeated denials, restart recoveries) for projects with autonomy on, plus internal app errors without any text; background tasks of Antigravity and Claude now track their progress, and one that is silent for 20 minutes no longer hides a stuck turn while a restart waits. Nothing is stopped automatically.

- Web client rendering is faster and drops unnecessary re-renders: Overview no longer re-renders on unrelated chat streams and caches its derived lists, Sidebar preserves `ProjectGroup` memoization on chat switches, open coordinator/progress/cross-review cards stay memoized during streaming with isolated countdown timers, and Composer typing no longer re-attaches window/viewport listeners on every keystroke.

- Antigravity sessions with shell off or read-only roles now explain those limits in the system prompt, and interactive Antigravity turns automatically continue once in-turn after a role refusal instead of stopping silently without a reply.

- The Overview coordinator is now strictly read-only on Claude, Codex and Antigravity (no shell, file writes or connectors) and keeps all its chat, backlog, plan and archive tools; the Reader role now also works with Antigravity, only inside the external boundary.

- Redesigned Mac Overview pages: Projects shows only the projects in progress with their waiting, running and unread chats and a short plan chip, Needs you is grouped by project with a "Done in the last hour" list, a project's page has one-line chats with an auto-archive countdown and foldable plans and build queue, and the coordinator stays at the bottom of every Overview page.

- Polished Mac window titlebar and chat composer strips: smaller Overview/Chats switch height, inset neutral "…" menu button, titlebar bottom border, vertical breathing room under the live activity strip, restored inline Queue panel above the composer, and a "Send all now" / "Interrupt and send all" button to combine and send the entire message queue at once.

- One window shell for Overview and Chats: the same left column with projects or chats and one footer, a compact icon switch, ‹ › with ⌘[ / ⌘] and a two-finger swipe through the visited pages; chats have a plan chip and one "…" menu in the header, and a single status line above the message field

- Mobile remote on Mac no longer stops reconnecting permanently after a transient Supabase Realtime join error, malformed frame, or 403 response, and waking the display now restarts a remote channel that stopped in a failed state (logging its state in `remote`).

- Completed, closed, replaced and stale handoff plans now leave the Overview project rows at once and open from one Plan archive row on the project's page, with search, steps, chat links and Restore; done chats are now auto-archived after 20 minutes by default (checked every 5 minutes; a stored 1-hour timeout moves to 20 minutes once, longer ones stay).

- A restart requested by an agent no longer waits forever for the same chat: after 2 minutes of silence the app stops that chat's hung turn or leftover background tasks, 30 seconds later it stops waiting for them, and the `lifecycle` log names what holds a pending restart.

- Overview project pages and the normal-mode Chat Archive now scroll smoothly without frame drops even during background chat activity: Overview project pages flatten plans and chats into a lazy value-compared list with cached plan state and single-pass plan rows, while the Archive loads incrementally (40 chats initially, +50 on scroll or via "Show more"), searches across the entire archive, and preserves your exact scroll position after opening and closing an archived chat.

- With the new Launch tasks switch (off by default, next to Autonomy), the Overview coordinator can at your request launch handoff cards and plans, start next steps, pause, resume and change plans; launches stay within 6 an hour and 20 a day, need 20% of the limit, skip projects with Operator, your Chrome, mail, the Keychain or no sandbox, and the chats carry a Coordinator badge.

- Paired Chrome profiles now reconnect automatically within seconds (including after a timed-out browser action settles or a stale native port stops answering), log connect and disconnect events with their reason in the `browser` app log, and return a clear recovery hint when disconnected. Update extension files in Settings > Browser and reload the Switchboard extension in Chrome to apply.

- With Autonomy on, the Overview coordinator now checks plain requests to clean temporary and build folders: in the default Trial mode it only writes a recommendation on the card and counts how often you agree, in the Live mode it allows such a command once by itself and leaves every doubt to you with a reason; Off / Trial / Live is in the coordinator's header and in Settings, all decisions are in the Actions list or the access review, and in the Live mode you can also tell the coordinator to allow or decline such a request.

- Approval requests now carry verified details of the command, its sandbox and its folders, and a strict classifier can recognize plain cleanup of temporary and build folders; no request is answered automatically yet, and every card still waits for you.

- With the new Autonomy switch (off by default, in the Overview coordinator and in Settings), the coordinator quietly adds a digest when the chats it started are finished and once continues a chat that went silent, within daily budgets and only with enough quota; a chat it stopped but could not continue appears in Waiting for you.

- The Overview coordinator now adds one final `feature-video-guide` walkthrough step to handoff plans that ship a notable UI feature (one video per plan, skipping bug fixes, single-control tweaks, and non-UI work).

- At your request the Overview coordinator can now write to other chats, stop and continue them, change their model or reasoning effort, and list what waits for your approval; every action appears in a new Actions list in its panel, with Undo for model changes, archiving and messages that are still queued. Turns that the app started itself (after a limit reset or a restart) cannot change other chats, archive them or prepare handoff cards.

- Fix decision cards in the Overview coordinator being collapsed or squeezed to half the window height by the page's outer scroll view.

- Messages sent by the Overview coordinator now carry a persistent `origin` (restored across reloads via `CoordinatorMessageNote` and `coordinatorSent:` records), display a visible RU/EN "Координатор" / "Coordinator" badge in Mac and Web transcripts and queues without mutating message text, preserve attribution on copy, search, triage, stall retry, and `ChatDirectoryRuntime` reads, never merge in the queue, flip to user origin if edited in the queue, and track fail-closed `turnInFlightID`, `lastTurnOutcome`, and `queuePauseOwner`.

- Cards, bars, and long error or warning banners now always leave room for the conversation and the message field, even in a low window or with the files panel open: a tall card or banner scrolls inside its own area.

- Clicking Launch on a handoff card or plan step 1 in the Overview coordinator now opens the newly created chat immediately (including chats in other projects) while keeping unsent coordinator text and staying in the coordinator on failed launches or when more cards remain in the stack.

- A card or a long warning can no longer stretch the page beyond the window: the Overview coordinator, the message field, the sidebar and scrolling stay in place whatever a page shows; activity spinners in the sidebar keep turning after you return from Overview.

- Large text pastes (>15 KB) in the Mac and Web composers now auto-attach as `.txt` files (`dropped-files/` on Mac, `remote-inbox/` on Web) with localized RU/EN chips so agents can read or move the file directly instead of re-emitting long text; static Overview coordinator instructions moved from per-turn messages into the system prompt (leaving only the 1-line open project page note per turn); `usage_summary` omits `top_subagents` on paginated calls (`offset > 0`), `inspect_chat` accepts unambiguous 8+ character chat UUID prefixes, and `complete_handoff_step` automatically records and forwards `changed_files` to the next plan step.

- Agent-invoked zsh shells now run with `NULL_GLOB`, `PIPE_FAIL`, and `NO_BG_NICE` via a read-only Switchboard-managed `ZDOTDIR` (eliminating `no matches found`, `| tail` exit-code masking, and `nice(5) EPERM` noise without modifying `~/.zshrc`), Antigravity boundary path checks decode `%20` and `file://` paths safely so granted folders with spaces are not falsely rejected, and mediated `git` fails fast with file-route instructions on `--pathspec-from-file=-` and `hash-object --stdin-paths` to prevent `nono` pipe hangs.

- Handoff and handoff plan cards now warn when launching without a worktree into a project where another chat is working or holds the verification release slot (with a one-click "Use worktree" switch), and `scripts/verify-project.py` now reports blocked local branch sync accurately, reclaims expired or orphaned release slots (`--claim-expired`), accepts batch IDs in `cancel` with structured errors, and overwrites `install-attempt.json` atomically on reinstall.

- The agent browser takes screenshots reliably while its window is hidden or covered, and a stalled screenshot now fails after 8 seconds without blocking the session; `browser_input` accepts `action="batch"` with up to 15 form steps in one call, unattended runs end after parking a tab for you instead of waiting up to 10 minutes, `browser_verify` can check that an element is visible without text or URL, short action IDs work, and `navigate_page` can reload the page.

- Moving a project folder via "Choose moved folder..." now also relocates Antigravity/ACP sessions and copies the project's Claude `memory/` folder alongside transcripts, and `scripts/relocate-repo.py` provides a dry-run, apply, verify, and rollback workflow for renaming the local repository folder.

- Centralized Switchboard's display names and stable identifiers in `app-identity.json` (synced with Swift, Python scripts, Web, Chrome extension, and CI checks via `scripts/check-app-identity.py`), renamed internal Swift modules and symbols to brand-free neutral names (`AppCore`, `AppTranscript`, `AppUI`, `AppMain`, `WorkspaceModel`, `AppPalette`), added `ContextDesk.MobileRemote.v1`, `Switchboard.WebPush.v1`, and `Switchboard.BrowserImportPolicy.v1` to reserved Keychain items, enabled dual-listening on the Switchboard restart notification, and added `guides/renaming.md`.

- Handoff plan steps accept a completion summary of up to 4 KiB, a plan document stored in the target project no longer shows a cross-project warning, handoff, chat, backlog and settings-request tools accept a project's name, folder name, path or UUID, and Antigravity chats are told how to explore with the shell when the built-in research subagent cannot run commands.

- Claude coding workers (`run_coding_worker`) now default to 45 turns (max 60, with matching options in Settings), accept up to 1,500 characters per `decisions`/`constraints` item and 1,000 characters for `verification_command` with matching schema limits and indexed error messages, and persist their token counts so `usage_summary` reports coding-worker usage separately and in totals.

- Scheduled runs with the Routine operator role no longer load Gmail, Calendar and other connectors by default, which saves about 95k context tokens per Claude run; turn on "Mail and connectors (read-only)" in a job's advanced settings, or pass `allow_remote_connectors` to the schedule tools, for jobs that need them.

- Mobile web screens now keep empty breathing space at the bottom (the safe area plus a small fixed margin) across the chat composer, Overview, sidebar lists and settings, bottom sheets, sign-in, empty states, and image lightbox, so the last item and controls stay off the screen edge; the space collapses when the on-screen keyboard opens without jumping the chat scroll position, and desktop layout is unchanged.

- Clicking a link to a local HTML file now opens it in the default browser, at its `#anchor`, from chat messages, the Overview coordinator, document previews, project files and the chat's mentioned files; Preview stays in the right-click menu, a missing file shows a message with its path, and links to files with spaces in the path work in more places.

- `prepare_handoff` and `create_handoff_plan` can now replace an earlier unlaunched card or plan of the same chat via `replaces`, withdrawing the old card, marking replaced plans as closed (`Replaced`) in Overview and the plan bar (while keeping finished steps of a partly run plan in history and refusing launched, running, or other chats' cards), and listing remaining `open_cards` in the result.

- Dragging files onto the Overview coordinator panel now ignores drops while the command palette or image viewer covers the panel, keeps the drop highlight non-interactive so clicks and text selection never block, and is verified across the full expanded panel, handoff cards, and collapsed bar.

- Chat links with `mobile:` and `web:` IDs now open active and archived chats from plain text, inline code and Markdown links across the Mac app (including the Overview coordinator) and the web client, ignore trailing punctuation, and show a short reason when a chat cannot be opened.

- Restoring a chat from the archive now opens it with the cursor in the message field, on the Mac and in the web client's archive search; you can write in an archived chat, and sending restores it first (the text stays in the field if the restore fails), a restored chat is no longer auto-archived right away, and the chat's event log names what archived or restored it.

- The web client now checks the connection when it opens or returns to the screen before it reports the Mac as unreachable, offers "Check again" with a clear result, and no longer guesses that the Mac is asleep; the Mac keeps its remote channel alive while the display is off, checks it when the display wakes, and logs why it disconnects.

- Handoff plan steps now show "Not done" only when the agent reports it explicitly (or the step's chat failed), never because of words in the summary, on the Mac and in the web client; Overview rows no longer change size or move their text under the pointer.

- Fixed chat input and clicks stopping across all chats after collapsing an expanded document or video preview, caused by SwiftUI's animated removal transition leaving the preview's transparent `NSViewRepresentable` host over the chat.

- Handoff cards and plan steps without a named model now start with the target project's default provider and model (then the app default) instead of the Overview coordinator's or the open chat's, show the provider in the header, and report a default provider that is not installed or not connected instead of silently switching to another one.

- Overview now shows each project's latest completed handoff plan with its steps, lets you close and restore unfinished plans (one by one or from a list), and folds plans that never started or have been idle for a week into "Old plans"; closed plans no longer look active on the Mac or in the web client.

- The web client now shows the same per-commit version as the Mac app (for example `1.2.179` instead of `1.2.0`); a web deploy that cannot compute its version stops instead of publishing the wrong one.

- Agents are now told only about tools and access requests that exist in their chat (no app log, restart or settings-proposal hints where they are missing), and Claude, Codex and Antigravity share one rule for choosing between the main browser and the agent browser.

- Claude chats inside the external boundary now show an approval card for each command on the role's ask list (such as `git reset --hard`), scheduled runs refuse such commands with a clear reason, and removing a folder inside the chat's own temporary folder with `rm -r "$TMPDIR/..."` no longer asks.

- Routines may now delete folders in `/tmp` and other working places; only recursive removal of the root, home or top system folders is refused, in every spelling.

- Scheduled runs no longer see other chats and cannot restart the app; they keep project diagnostics and, in Switchboard's own project, the app log.

- Claude can read the project's development `.env` files (`.env`, `.env.local`, `.env.development*`, `.env.test*`) with its file tools when the project allows it; other `.env*` files, added folders and all writes stay closed, and Hugging Face token files stay closed inside the Python access set.

- When Claude tries to write to `/tmp`, the refusal now names the chat's real temporary folder instead of suggesting a new folder permission; the Vercel access set now warns that it opens the Vercel sign-in token.

- The Overview coordinator keeps its project's role and choice of agents but no longer receives added folders, shared folders, Keychain items, proxy credentials or role add-ons; mail approvals are now recorded in the access log as real decisions.

- Fixed `==` comparisons in chat messages (such as `autoAdvanceEnabled==true, approvedSteps[stepKey]==nil`) being parsed as `==highlight==` markup and losing the `==` signs; explicit `==highlight==` now requires clear boundaries around the markers and stays inside user message bubbles on wrapped lines.

- Claude coding workers started by Antigravity chats now appear in the sub-agents bar and panel with their task, model, live steps, turn count, elapsed time, changed files and result or error; Stop stays available, earlier workers of the chat remain readable after they finish and after a restart, and secrets are removed from what is shown and stored.

- The Overview coordinator now gets shorter tool outputs by default (a compact `list_backlog` view with `pending_close` markers, one-line inbox notes, single-item full read via `item`, and `limit`/`offset` paging; a 12,000-byte output cap for Claude and Codex coordinators while Antigravity keeps its 9,000-byte cap; explicit truncation markers and recovery hints on every cut response), `inspect_chat` omits `turns`, `app_events`, and `refused_requests` when `kinds` or `query` is set (re-enable with `include_diagnostics: true`), and full tool-call arguments such as `create_handoff_plan` steps can now be read via `tool_chars` (or filtered `message_chars`) up to 50,000 characters instead of being cut at 400.

- Scrolling up slightly in a chat on the mobile web client (for example right after opening it from Overview) no longer jumps to the beginning when older messages finish loading or earlier messages expand above the viewport; opening at the latest or unread reply, streaming updates, and returning from the background keep their expected position.

- Messages sent to the Overview coordinator while it is replying now appear at once in a queue panel above its composer (even when the panel is collapsed, under a handoff card, or after switching Overview tabs), where they can be edited, reordered, sent now, resumed, or removed; messages sent to an existing coordinator during an app restart are held for the next launch without leaving a stale sending bubble, refused queue edits return to the coordinator's field, and files can be dropped onto the coordinator panel.

- Everything that used to scroll sideways behind a hidden scrollbar is now reachable with a normal mouse: the archive filters by project from a dropdown with a separate `Auto-archived` toggle, the sub-agents bar keeps only its summary and `Show`, servers, routine badges and composer attachments wrap onto more lines, code and diffs in the sub-agents panel wrap, a zoomed image can be dragged, and the web composer's chips wrap in a narrow window with a mouse.

- Handoff plans at the top of a chat now use one compact non-scrolling line (plan title, progress, auto-advance state, and current step) with a separate `Parent chat` block above the steps in the plan popover, while standalone handoff links no longer scroll sideways (multiple children collapse into a `Handoffs (N)` menu); the chat window header breadcrumb now uses the available toolbar space, prioritizes the chat title with ellipsis and a full `project / title` tooltip, and no longer collapses to one letter next to free space.

- Overview's `Needs you` tab is now a single hairline-separated queue with `Action required` on top and `Read` (unread finished answers with `Open` and `Mark read`) below, reusing the short action tags and removing duplicate unread/notice rows between tabs; copying a chat reference (`switchboard-chat:<ID>`) now works from an inline or hover button and the right-click menu on every chat row, card with a handler chat, plan step, and routine in Overview and on project pages.

- Overview's `Projects` tab now shows active projects under `In progress` with expandable handoff plan progress (current step out of total, next step, auto/manual/paused mode, stopped or failed state, and multiple plans per project), links back to active plans from `Needs you`, and replaces `No changes` with a searchable `Project status` list (`Main`, `All`, `Hidden`) showing each project's latest work and date (including archived chats) so every registered project opens its project page.

- Overview project tiles now say whether a chat only needs reading (`Read`, with an outline bubble) or an action, and list unread answers above running chats; `N more` expands the tile in place, an arrow after the project name marks the way to the project page, and a right-click on a chat row copies its reference.

- Overview now has two tabs: `Projects` with the project tiles and the coordinator below them, and `Needs you` with everything that waits for you; tiles no longer repeat waiting chats and link to that tab instead, project pages are as wide as the main page, the coordinator's unsent message survives an app restart, and the coordinator always opens in its Overview panel, never as an ordinary chat.

- The app version now grows by one patch number with every commit since the last release (for example 1.2.165 instead of a constant 1.2.0), so each build is recognizable by its version; a new release such as 2.0.0 starts again at patch 0.

- Turns without visible progress now show a bilingual banner naming since when and on what they are stuck, with Stop and Retry buttons (Retry never replays automatically or on uncertain outcomes); large or streaming tool arguments show their live size and duration, clearly runaway output (65,536 single-step output tokens or 128 KiB of streaming tool arguments) stops automatically without replaying, long legitimate tool calls and active coding workers/background tasks are never marked stuck, and stuck turns no longer block a pending app restart forever.

- Opening a chat with very long messages of yours no longer freezes the window while their bubble width is measured: messages over 2,000 characters take the full bubble width.

- Agent-facing instructions (including Claude and Codex adapter guidance), per-message notes, and `switchboard_chats` tool descriptions, errors, and result messages no longer carry Russian duplicates and are sent in English in both app languages, which shortens every prompt; the app interface stays bilingual, and older transcripts still hide the Russian notes.

- Reconfigured GitHub Actions and local nightly testing: `Web tests & build` (`ubuntu-latest`) stays automatic on every push and PR, `macOS headless tests & app build` (`xcode-27`) now runs only on `workflow_dispatch` and `pull_request` with `cancel-in-progress: true` on all branches, the local nightly run now executes the 4 offline Python suites (`BrowserRuntime`, `UserChromeRuntime`, `SandboxRuntime`, `test-verification.py`), stages `nono` with a non-tmp `SWITCHBOARD_DATA_ROOT`, and reports `.quarantine` Swift tests non-blockingly, and `scripts/test.sh` now supports `.critical` and `.quarantine` Swift Testing tags (`--critical`, `--quarantine`, `--include-quarantine`).

- Updated the built-in `Overview` coordinator instruction (`CoordinatorNote`, now English-only across all UI languages and providers while still stripping legacy Russian notes from saved transcripts) so ideas, remarks, and design discussions go to the backlog while handoff cards and plans are prepared only on explicit launch/preparation requests; dependent tasks go into one plan (`create_handoff_plan`), parallel tasks use separate cards, outdated cards are avoided or named when replaced, backlog entries check existing items and keep screenshot paths, plans reference decisions and files from other chats, and the coordinator avoids silent waiting or presenting guesses as facts.

- Starting an older Switchboard after a newer one no longer loses data silently: unknown stored values fall back to safe ones (a custom role that cannot be read keeps no rights), and before the first write the original database is copied to `metadata.sqlite.pre-downgrade-backup` with a notice in Overview; the chat minimap keeps its hover preview open while an answer streams and hides it when a drag ends outside, and a bare web address no longer takes the bracket after it into the link.

- Switchboard Web live text, message delivery, and Overview are more reliable: opening a new or missing chat no longer disables live text for the whole session, and a running chat retries live streaming with backoff (`15s -> 30s -> 60s`, up to 3 tries) or when you return to the tab; resuming a failed original-file attachment upload no longer strands the message as "Sending..." or duplicates the draft; removing a message from a paused queue clears it instead of leaving a phantom bubble; non-message commands (approvals, controls, handoffs, new chats) proven absent now show `Send again` / `Discard` instead of staying stuck as unconfirmed; unpersisted live text clears after a post-turn fetch or turn change; hidden projects no longer leak into Overview `Waiting for you` or badge counts; the Mac caps live reply bursts at the 100K cloud limit on character boundaries, re-announces a restart if new work arrived while saving, and skips redundant cloud snapshot rebuilds on pure live-text deltas.

- The agent browser and My Chrome are more reliable: cleanup at launch can no longer delete a browser profile that is just starting; a tab parked for you a second time no longer counts your earlier `Done`, and its card says when the chat's agent is not connected or signed in yet; a page you are typing in is no longer closed as unused, a failed close is tried again, and pop-ups close with their tab. In your own Chrome, typing over the same selected text no longer doubles it, `Enter` and `Space` respect shortcuts and pages that cancel them, revoking access stops a waiting command at once, and large uploads no longer time out between chunks in Switchboard. Click `Update extension files` in the Browser settings once to get the extension part.

- Chats with running background tasks, sub-agents, a coding worker, or a cross-review can no longer be archived and say why, while a confirmed `Delete chat…` stops that work and its processes and no longer leaves the app waiting to restart; handoff plan auto-advance pauses for re-approval when the target role or its rights changed (also under the same role), resumes correctly for steps without verify build, and `Launch now` in the countdown keeps the card's add-ons, verify-build choice, and page; auto-archive leaves the open chat, recently read chats, and chats that created an unfinished plan; cross-review requests wait for a clean end of the turn, and schedule tools no longer see removed projects.

- Hardened Overview card actions and the Overview coordinator: overview actions never auto-replay across restarts or engine-turn rejections, post-send delivery failures downgrade `.accepted` to `.unknown`, Mac and Web preserve form drafts and card-refusal errors across digest updates (with fresh remote snapshot rereads and save-race locking), starting a new coordinator conversation is refused while cards or active work are open, non-current coordinators lose archive authority (with boot deduplication and unarchive/auto-archive/Web toggle guards), active coding workers and cross-reviews are tracked across Overview/idle/restart checks, and coordinator chats skip `TurnChecks` without leaking `.waiting(.reply)` to Web while keeping real approvals visible.

- Claude coding workers now stop as soon as any permission, shared folder, or coding worker setting that applies to them changes, or their project or chat is deleted; messages wait in the queue until the worker has really exited, a request over 64 KiB is refused with a clear reason, and workers left over from a crash are stopped at the next launch.

- Raised the default Claude coding worker turn limit (`--max-turns`) from 25 to 35.

- Overview action scripts now enforce project `allowedDomains` inside the `nono` boundary (failing closed if no valid hostnames remain) and pin mediated `git` accordingly; Claude coding workers now apply the full role hook set (`Bash` and own-subagent `SendMessage`), allow approved project MCP servers from the parent permission profile, and disallow `AskUserQuestion` across all roles including `Operator`.

- Antigravity chats now stay marked as working everywhere (sidebar, Overview, Web/phone, Fringe, and `list_chats`) while their Claude coding worker runs, suppress premature turn-finished notifications/checks, block quit/restart/archiving/auto-advance until the worker ends, automatically continue the chat if Switchboard closes mid-run, surface failed wake-ups as needing attention, count coding-worker steps by unique assistant turns with a hard `--max-turns` ceiling, and raise the default worker timeout from 10 to 20 minutes (up to 30 minutes).

- Running-build detection now stays accurate after `git pack-refs` packs `main` into `packed-refs`, attributes commits from linked git worktrees properly, and stops letting older local dirty builds suppress update wakes; the verification queue also locks batch pruning against active executor work, protects the latest published batch for 15 minutes, and refuses to overwrite a pending restart build without `--take-over`.

- The `Overview` coordinator message field now uses the full inner width for typed text (moving the model picker, microphone, and send button to a row underneath, as in normal chats), and the handoff plan popover wraps its per-step pickers, add-on checkboxes, metadata, and action buttons so content fits cleanly inside the popover without clipping on the left.

- Moved the `Overview | Chats` mode switch in the Mac title bar from the center (under the notch) to the left, next to the window buttons, while keeping it clear of the sidebar toggle, back button, and chat title across window widths and sidebar states.

- Handoff cards and handoff plan steps now preselect the provider, model, and reasoning effort that the user asked for (including aliases like `neon`, `opus`, and `sol`), both in normal chats and in the `Overview` coordinator panel. `prepare_handoff` now accepts optional `model` and `effort` fields, handoff tools report the resolved selection or any issue back to the agent, manual edits on the card always win while remembered defaults apply when no model is named, and unknown, disconnected, or unsupported selections show a warning and block silent fallback launches (including pausing multi-step auto-advance with the exact reason).

- The coordinator panel in `Overview` has its own background tone and a shadow above it, so it no longer blends into the page. When open, it takes about 80% of the page. It opens and closes more slowly, and the project tiles now move together with the panel instead of jumping to their final size at once.

- `Overview` uses compact rows for `Important` items (with `Resolved`, `Open task`, and `Open report`), aligns the page and the coordinator panel to one width, lets the coordinator's messages use the full panel width, and expands or collapses the coordinator smoothly by focus (click inside to expand, click outside or press `Esc` to collapse while keeping the draft and running reply).

- The agent browser closes by itself when nobody uses it. The agent's tabs close 3 minutes after its last browser call, and every call extends that; when the chat has finished, they close 3 minutes after the end. Scheduled tasks follow the same rule instead of their 10 minutes. While you type or click in that browser it stays open. Before, only `browser_close` and the limit of scheduled tasks did this, so a forgotten browser of an ordinary chat stayed open. When the agent did close its tabs, the empty browser now quits 10-20 seconds after the turn ends instead of 90 seconds after the close. The app also closes a browser whose managing process crashed. Tabs that wait for you, tabs you opened and your own Chrome are not touched.

- The coordinator in `Overview` has a model picker next to the message field: model, reasoning level and provider. A new model applies from the next message. Another provider cannot continue the conversation, so the app says so first, then starts a new one and keeps the old one in the archive. The choice survives a restart and holds for new conversations. The coordinator's role is fixed and no longer has a picker on its full-size page or in Switchboard Web.

- A chat no longer reports your Chrome as disconnected right after Switchboard restarts. The extension needs up to 30 seconds to reconnect, and the first command used to fail at once; now it waits up to 40 seconds and then runs once. If Chrome is really closed, the refusal still comes at once after that. Click `Update extension files` in the Browser settings once to get this.

- The coordinator in `Overview` can archive a chat when you ask it to, and bring it back from the archive. It leaves alone a chat that is running, waits for you or has queued messages, and says why. If an unfinished handoff plan still needs the chat, it asks you first, because the card of the next step may be lost.

- A chat in `Needs you` can be marked `Resolved`, separately from `Not relevant`: use it when you have done what the chat asked. The card goes away and does not return after a restart or when the agent only repeats the same question; a new question shows again. Your reply in the chat still resolves the card by itself, and opening the chat does not. A failed chat you settled no longer comes back as a question. The chat's menu in the sidebar has the same action.

- Switchboard Web shows a reply while it is written about three times per second instead of once, and the chat is no longer written to the cloud again every second: the text and the agent's current action go straight to the open chat, and the cloud stores each message once, when it is finished. After a lost connection the text continues from the start of the message. Older web clients, and a browser whose live channel does not work, get the text from the cloud as before. Needs no Supabase migration.

- Switchboard Web shows when the Mac app is about to restart: a line at the top of every page says that the restart waits for the chats to finish, then that the app is restarting. It goes away once the Mac is back, when the restart is cancelled or when the connection is lost.

- On a phone, the sidebar of Switchboard Web opens and closes only when you act. It no longer opens by itself at launch or each time you return to the home screen with `Cancel`, Back or the back swipe; `Open chats` and the sidebar button open it.

- The activity indicators of Switchboard Web keep moving on a phone with Reduce Motion: they fade instead of freezing. The sidebar now also shows one for a chat whose sub-agents or background tasks still work after its turn ended, as `Overview` does.

- A message sent from Switchboard Web stays in the chat from the moment you send it. Its delivery is shown under the message itself: sending, waiting for the Mac, received by the Mac, or not sent with `Send again` and `Move to the message field`. It survives a page reload and a chat switch, two equal messages stay two, and sending again cannot deliver a message twice. A second message sent before the Mac took the first one now joins the Mac's queue instead of being refused.

- `Overview` on the Mac has the coordinator at the bottom: one chat for all projects. Write what to do and it prepares a launch card for a new chat in the right project; you start it with a button and the chat appears in the project's tile. Ask what is going on and it answers across all projects. On a project's page a task goes to that project by default. The coordinator starts nothing itself and does not write to other chats.

- The Mac app no longer slows down as the archive grows: finding a chat and updating the sidebar, `Overview` and `Needs you` no longer go through every archived chat. When the window freezes for more than 50 ms, the app log now names the functions that ran (`app_log`, category `perf`).

- `Overview`, the schedule and the archive on the Mac no longer show the text cursor of the chat behind them: the pointer is an arrow, except over text that can be selected and over controls.
- Finished steps of a handoff plan are now archived like other chats once the next step has started; before, every chat of a plan stayed until the whole plan was finished.

- Long chats stay smooth while an agent writes: the chat minimap on the Mac no longer rebuilds the preview of every message on each update, and the Mac and Switchboard Web read only the start of a message for its preview.

- The first message in an existing Antigravity or Codex chat after an app restart no longer starts the agent process twice, and steps of the Claude coding worker update only its status bar instead of the whole window. The app log now has timings for sending a message, starting an agent process and saving the app state (`app_log`, category `perf`).

- The hand cursor now appears over every checkbox, switch and stepper on the Mac, and over the buttons that lacked it: the document preview, the command palette, the image viewer, attachments, the model list and the chat files.

- A question in `Needs you` on the Mac now says what to decide, what happened and why it matters, with up to three buttons for the replies the agent itself offered. A button sends exactly its text to the chat, once: a chat that changed meanwhile gets nothing, and when the outcome is unclear the page says so and does not offer the reply again. Permission requests, question forms and launch cards are answered as before. `Not relevant` removes a question until the next reply in its chat, more than three waiting chats fold under `N more`, and a chat that only asked you to launch its card stops waiting once you did. A scheduled task's message shows its request first and the reason below, and a message that a project card already asks about is no longer listed twice. The questions come from the same check that ran before, so a finished turn still costs one light model call; chats that already wait are checked once more after the update.
- A chat whose launch card you already launched no longer stays in `Needs you` with the request to launch it.

- The Mac window has two modes with a switch in the middle of the window's title bar: `Overview` (`⌃⌘1`) and `Chats` (`⌃⌘2`). The app opens in `Overview`, which hides the sidebar; a chat, the schedule or the archive opens in place of the tiles, and Back (the button at the top left, `Esc` or `⌃⌘←`) returns to the project's page or to all projects. `Chats` is the window as before, with the sidebar as you left it. Switching keeps the open chat and its draft, and `Overview` always opens the tiles of all projects. The switch shows how many entries wait for you and replaces the `Overview` row of the sidebar. `Schedule` and `Archive` are also in the `Go` menu. Archiving or deleting the open chat no longer closes the `Overview` page. An opened chat stays loaded behind the pages.
- Showing or hiding the sidebar lays the chat out once and then moves it smoothly; before, the text was laid out again at several widths on the way. The thumb of the mode switch glides at once, also while the window is busy. Pages change with a short fade (not with Reduce Motion), and the scroll bar of the sidebar and of `Overview` no longer flashes when they appear.

- `Overview` on the Mac shows one tile per project instead of project chips and long lists: what needs you on top, then each project with up to three chats (waiting for you, working, queued, done and not yet read), `N more` and the number of chats that wait. A running chat shows its finished steps, for example `3 of 5`, when the agent keeps a step list. Projects with nothing new share one `No changes` line. A project's name opens its page with all its chats, their latest result or current action, `New chat`, `Archive all done`, the build queue, and the blocks and routines of its Overview module.

- Project cards on `Overview` have buttons on the Mac and in Switchboard Web. A click runs the project's action script inside the external boundary (up to 30 seconds), or sends one action to the project's hidden handler chat, with the text you approved or the option you chose. A card that changed since you saw it is refused, a double click runs once, and nothing is repeated: when the result is unclear, the card says `Not confirmed` and stays locked until you unlock it. The handler chat opens from the routines block.

- `Overview` replaces `Needs you` on the Mac: project chips on top, then what waits for you, what is in progress (with the build queue) and what is done, with `Archive` and `Archive all done`. A project can turn on the Overview module in its settings (off by default): the page then also shows cards, metrics and events from a JSON file in the project, plus the project's routines with `Open chat` and `Run now`. Chats of routines in such a project stay out of the sidebar until you pin them or write in them; failures and approval requests still appear under `Waiting for you`.

- Switchboard Web has the same `Overview` page instead of `Needs you`: the Mac decides what waits for you, so both lists and badges match. Projects with the Overview module show their cards, metrics, events and routines, with `Run now` for routines. Updates from the Mac no longer resend the project list when it did not change. The project blocks, `Run now` and smaller updates need the new Supabase migration `202612230001_remote_overview.sql`; without it everything else works as before.

- `Needs you`, its badge, the Dock badge, the sidebar icon and auto-archive now use one state per chat. About 2 minutes after an agent's reply, a light model checks whether the reply asks you something and writes a one- or two-sentence summary; auto-archive reuses that answer. A finished chat that asks nothing no longer appears on `Needs you`, even if you have not read it, and neither does a chat whose agent will continue by itself, for example after a build; a chat with a failed turn stays there until you continue or archive it, or choose `No reply needed` in its sidebar menu.

- Agents can now leave a browser tab for you when a site asks for a CAPTCHA or a sign-in, and continue in another tab. A card on `Needs you` offers `Show browser` and `Done`; after `Done` the agent takes the tab back. Without your activity the tab closes after 10 minutes (30 at most), and the same limit closes tabs that a scheduled task left open after its run.

- Fixed `browser_cards` and `browser_next` in the agent browser: every call failed, so agents could not read a list of cards or go to its next page with them.

- Copied chat references (`switchboard-chat:ID`) are now clickable in messages on the Mac and in Switchboard Web, in plain text and in inline code, and open that chat. Every chat link has a chat icon and a tinted background, so it stands out from file and web links. On the web, references to chats that are not in the chat list stay plain text.

- The Mac sidebar now shows when the running Switchboard build lacks app code that is already in `main`, and how many commits it is behind. If a chat published app code without installing a build or requesting a restart, Switchboard sends that chat one message to do so; Switchboard never builds or restarts on its own because of this check.

- Agents working on Switchboard now always install the new build and request one restart after changing app code: the verification queue asks for a live check by default, reports when a published change is missing from the installed app, and no longer waits for a high 1-minute load to fall when fewer than two heavy jobs run. Turning verify build off now skips the queue and the live check, but keeps one build and one restart.

- Fixed false-positive "Unfinished" auto-archive holds on completed chats whose final summary includes passive or conditional closing notes (such as background CI still running or "let me know if it fails later").

- Chats and projects now load after going back to an older build even when a newer build stored a status it does not know: an unknown status reads as stopped or paused, so nothing resumes on its own. This protects builds from this version on.

- Fixed browser instructions for Antigravity chats: the agent browser's action for choosing an option is `select`, not `set_value`.

- Fixed `inspect_chat` reporting the project folder instead of the worktree folder for chats that work in a separate worktree.

- Added version display in the Mac app and Switchboard Web: the Mac sidebar shows the running version, build and build time, plus the staged build while a restart waits; the web sidebar shows the loaded web version and the Mac app's version, and opening it checks whether the server has a newer web version. The message a chat receives after a requested restart now names the running version.

- Added Antigravity (Gemini) models as cross-review reviewers: ask for a cross-review with Gemini 4 Neon in any chat, or use `/cross-review --reviewer=neon:high`. The review runs isolated from project files, tools and chat history; default reviewers are unchanged.

- Fixed the agent browser staying open after `browser_close`: the scheduled quit now also runs when the chat's agent process ends within the 90-second grace period, and later browser calls no longer cancel it. `browser_status` with the closed session reports whether the browser quit, was kept (and why), or the quit was interrupted; `browser_close` can then be repeated.

- Fixed My Chrome (`switchboard_user_chrome`, extension `1.5.1`) typing into rich-text editors such as Discord's default message box: typed and multi-line text now reaches the editor itself, so Send turns on and Enter submits the full text. Placeholders and styled switches drawn over a field no longer cause `element_obscured`.

- Switchboard Web now shows the active chats of every project, new ones included, without a per-project switch: projects hidden in the Mac sidebar appear in a separate collapsed `Hidden projects` section with attention, running and unread marks. Removed the `Phone` pane from Project Settings.

- Stopped truncating long bare URLs with `…` in native macOS chat transcripts (including blockquotes and wide tables), so full URLs from all agent families stay visible as written.

- Hid secondary Antigravity models (`Gemini Carbon`, `Gemini Helium`, `Gemini Hydrogen`, `Orchestrator (Carbon)`, and `Orchestrator (Neon)`) from Switchboard model pickers across macOS and Web while keeping raw discovered models intact for internal progress summaries and existing chats.

- Updated the pinned Antigravity CLI compatibility and official darwin_arm64 archive from 1.5.26 to 1.6.2.

- Added seamless cross-agent coding delegation for Antigravity (Gemini) chats via `switchboard_chats:run_coding_worker`: global App Settings toggle (on by default, targeting Claude Opus 5.6 at medium effort, `--max-turns 25`, 10-minute wall-clock timeout) with per-project overrides in Project Settings → Model, live `<switchboard-current-turn-context>` delegation rules, sandboxed Claude CLI execution under the parent chat's exact `nono` / project permission boundary, live `CodingWorkerBar` progress with Stop control, and one-shot wakeup reporting for completion, plan-mismatch escalation, timeouts, and rate-limit fallbacks.

- Defaulted `prepare_handoff` guidance in `AgentAutonomy` to `worktree: false` (reserving `worktree: true` for explicit separate-branch requests or parallel edits in the same repo) and added a one-time `SavedState` migration moving saved app and project Claude defaults from `claude-opus-5-5` to `claude-opus-5-6`.

- Changed the per-routine `keepChatsActive` option from a permanent auto-archive lock (`lock.fill`) to wait-until-read auto-archiving: run chats from routines with this option stay open while unread (without a lock icon) and, once read, follow normal auto-archive triage (archiving when nothing is needed from the user and holding open when user action is needed), while background routines without the option keep auto-archiving unread runs.

- Updated Claude Code compatibility to 2.1.355 and added Claude Opus 5.6 (`claude-opus-5-6`) as the default Claude model alongside Fable 5.2 (moving Opus 5.5 and adding Sonnet 5.6 under previous generations), updating `opus`/`sonnet` aliases and the Fable orchestrator context accordingly.

- Optimized Switchboard disk usage and retention for agent browser environments, Chromium caches, and verification batches: added automatic 14-day TTL + 40-entry LRU pruning of inactive closed unnamed `browser/environments/<UUID>` directories (protecting active non-archived chats, named profiles, locked executors, and live Chrome processes), automatic cleanup of deleted chats' unnamed browser environments, orphaned `~/Library/Caches/Switchboard/browser` mirror pruning, and legacy `~/Library/Caches/Context Desk` removal on startup; added `--disable-background-networking`, `--disable-component-update`, `--disable-breakpad`, `--metrics-recording-only`, and `--disk-cache-size=33554432` to `BrowserRuntime/chrome_host.py` plus transient Chrome bloat trimming (`BrowserMetrics`, `Safe Browsing`, `component_crx_cache`, `CertificateRevocation`, `GPUPersistentCache`, shader/code caches) on exit/launch/sweep while preserving cookies and session data; and added `scripts/verify-project.py prune` with automatic post-run/post-publish pruning of old terminal `.build/verification/batches` artifacts, logs, and stale `results` cache entries.

- Fixed Claude Code background sub-agents and background tasks stopping when interrupting a turn or sending a follow-up coordinator message: Switchboard now sends `perTaskStopAffordance: true` on `initialize` and `spare_background_tasks: true` on `interrupt` (Claude Code 2.1.330+ protocol), includes running background sub-agents in `ClaudeIntegration.activeBackgroundTaskIDs` (including foreground-to-background `task_updated` transitions), and refreshes background wait state on task/sub-agent completion so the live CLI process stays alive and continues running background work across coordinator follow-ups.

- Stopped My Chrome (`switchboard_user_chrome`) from stealing cursor, tab, or window focus on macOS: removed all `chrome.tabs.update({active: true})` calls from `UserChromeExtension` (`1.5.0`) and switched `click`, `type`, `key`, `scroll`, `batch`, and file-chooser `upload` to silent background isolated-world DOM actions with CDP `userGesture: true` (rejecting background out-of-process cross-origin iframe coordinate clicks with `active_tab_required` instead of foregrounding).

- Fixed native macOS activity spinners (`DeskSpinnerView`) and loading indicators (`WorkingIndicatorView`) freezing in a static state when mounted offscreen or with a zero initial frame inside a scroll view: both now observe enclosing scroll-view viewport/document changes and refresh animation on layout and origin updates so they resume immediately when scrolled into view and pause offscreen.

- Fixed role add-ons (`My Chrome` and `Mail and connectors`) being silently dropped on interactive `Routine operator` chats under the external boundary (`nono`), so `switchboard_user_chrome` and interactive mail writes attach as shown in the role chip while scheduled runs remain unchanged.

- Defaulted the Routines tab filter to Active so paused routines stay hidden until switched to All or Paused, and updated `AgentAutonomyTests` to match the updated Russian Switchboard state guidance.

- Added `create_scheduled_job` and `update_scheduled_job` channel 3 MCP tools to `switchboard_chats` strictly for interactive `Operator` chats across Claude, Codex, and Antigravity (`--schedule-control`), backed by the existing `ScheduleControl` atomic claim/receipt mailbox (supporting recurring routine creation, renaming, prompt/schedule/engine/model/effort/enablement edits, and `browser_session_import` configuration while keeping `roleID`, `precondition`, `route`, one-time runs, and deletion owner-only) plus a `DispatchSource` watcher on `schedule-control/` for immediate draining.

- Added an explicit opt-out toggle to disable verify build in Switchboard project chats (in the composer model menu with an active status badge on macOS, and a composer chip on Switchboard Web) and in `/handoff-plan` (per-step and plan-level controls, staged handoff cards, `create_handoff_plan` `skip_verify_build` support, `v4` `stepDigest` binding, and propagation into launched step chats' `<switchboard-current-turn-context>`), scoped to repositories with `scripts/verify-project.py` and localized in RU and EN.

- Hardened agent tool-call ergonomics based on Dec 20–21 transcript audit: `project_diagnostics` `preflight`/`all` now samples live per-process CPU (`liveCpuPercent`) and emits `canStartHeavy`/`heavyWorkReason` so agents do not `schedule`-poll on decaying 1-minute load when 0 heavy tasks run (paired with RU/EN `AgentAutonomy` guidance); `AntigravityToolGuidance` documents `app_log` `minutes` bounds (`1..60, <=15`); `browser_action(navigate_page)` defaults `type="url"` when `url` is supplied and clarifies `expectedURL` as the pre-action URL; `read_chat` falls back to `chat-index.sqlite` for archived chats; and `scripts/verify-project.py` accepts multi-argument `--native-tests`/`--web-tests`, optional `cancel --reason`, clear `run` usage hints, and a post-`publish` reminder not to run `git reset --hard`.

- Prevented `DeskModel.openChat` from lazily connecting Claude Code CLI when opening a read-only scheduled-run record, and stabilized GitHub Actions CI across Web performance profiling (`Web/src/components/perf.test.tsx`), `GitStatusStore` timeout concurrency tracking, and remote chat default effort expectations.

- Added a vertical tick-mark chat message mini-navigation bar on macOS (`TranscriptMinimap` in `TranscriptScrollView`) and desktop Switchboard Web (`ChatMinimap` in `ChatView`): renders short horizontal ticks along the transcript's left edge (distinguishing user vs assistant messages and bucketing long chats up to 60 ticks), highlights ticks currently visible in the viewport darker with zero per-frame layout overhead (`O(log N)` laid-out glyph lookup on macOS, `IntersectionObserver` + memoized streaming skip on Web), supports click/drag jumping (loading `historyBacklog` on macOS as needed) and hover preview cards with RU+EN accessibility labels, and stays hidden in document previews and on narrow/mobile viewports.

- Added agent-initiated plan cross-review via the channel 3 `start_cross_review` tool in `switchboard_chats` (interactive Antigravity, Claude, and Codex chats): when explicitly requested by the user in chat or instructions, agents can trigger a 2- or 3-round cross-review (with optional task, reviewer, author, effort, or `--resume`) directly without an extra click; Switchboard validates and consumes each request once before queuing a non-batched `/cross-review` turn on clean turn completion, discards pending requests on stop/error or launch recovery, rejects duplicates and calls during an already active review, and excludes scheduled jobs and chat-search chats.

- Kept running background tasks alive when stopping an active turn (matching sub-agent behavior): Antigravity (`ACPIntegration`) no longer marks running transcript tasks/sub-agents stopped or parks/terminates the chat worker on `outcome == .cancelled` (keeping transcript polling active until tasks finish or the user stops them manually), and Claude (`ClaudeIntegration`) keeps the CLI alive and stoppable for tasks tracked via `task_started`/`task_updated` as well as `background_tasks_changed`.

- Fixed Switchboard Web chat opening scroll position: opening a chat now lands on the start of the latest unread assistant reply (with a 16 px top offset when taller than the viewport) or at the bottom latest message, stays anchored through IndexedDB hydration, network reconciliation, and `content-visibility: auto` layout expansion via `ResizeObserver`, and preserves manual scroll-up across incremental updates.

- Added per-step model, reasoning effort, and browser/mail add-on controls for `/handoff-plan` across macOS, MCP (`create_handoff_plan`), and Switchboard Web: each `pending` step can now configure its own `model`, `effort`, `My Chrome` (`userChrome`), and `Mail and connectors` (`mail`) both when `autoAdvance` is off and during `autoAdvance` review/operation (persisted in `HandoffPlanControl.stepOverrides` and cryptographically bound into `HandoffPlanApprovedStep` / `v3` `stepDigest`), `create_handoff_plan` accepts optional per-step `model` and `effort` suggestions (overridden by manual UI selection, never permission/add-on grants), staged handoff cards inherit and toggle `My Chrome` and `Mail` add-ons, and Switchboard Web synchronizes per-step config via `handoff-plan-step-config:` and `handoff-plan-auto:` `stepSelections` with full RU/EN localization.

- Optimized Web client rendering, Markdown caching, sidebar timers, and CSS (Wave 4B): added `useEngineSelector` with narrow slices so `WorkspaceShell`, `Sidebar`, and `ChatDock` skip re-renders on streaming transcript deltas (`0` `Sidebar` commits vs 10 × 50 `ChatRow` renders), wrapped `Message`, `Sidebar`, `ProjectGroup`, `ChatRow`, `WorkingRow`, and `ChatDock` in `React.memo` (60x fewer `Message` renders per delta, 2.94x faster `ChatView` streaming duration in `happy-dom`), removed `Sidebar` root `useNow(60_000)` and `now` prop drilling (computing `ChatRow` tooltips lazily on hover/focus and gating `MacCard` `useNow(30_000, !online)` so online idle sidebars have `0` periodic commits), added block-wise `marked.lexer` + `DOMPurify` LRU caching with full-document fallback for `def`/`html`/footnotes/chat-links (9.00x faster multi-block streaming), removed idle 10 s `latestUpload` polling in `Composer` (polling only while an upload is `uploading`/`ready`), removed `text-rendering: optimizeLegibility`, moved wide/narrow sidebar animations to compositor-only `transform`, and enabled `content-visibility: auto; contain-intrinsic-size: auto 120px` on `.message`.

- Enabled Web IndexedDB transcript caching and bounded background prefetch (Wave 4A-2, Decision #6): turned on `VITE_TRANSCRIPT_CACHE_ENABLED` by default on the frozen `DB_VERSION = 1` (`switchboard-web-cache`) schema (keeping env and `localStorage['switchboard.disableTranscriptCache']='1'` kill-switches); allocated monotonic `fetchSeq` from `_meta.nextFetchSeq` across reloads and tabs, verified `_meta.owner` and `_meta.epoch` on every `readwrite` transaction (with `BroadcastChannel` epoch sync), enforced the 4-row `(existing.authoritative, incoming.authoritative)` vs `fetchSeq` merge decision table, enforced 7-day TTL, 50-chat LRU, 15 MiB byte cap, and full-sync removed-chat pruning; added cold-open hydration in `Engine.watch` (`stale: true`, never overwriting arrived network responses, always reconciling via `select('id,updated')`) and bounded background prefetch in `Engine.applyChanges` on `running: true -> false` (concurrency 1, max queue 8 dropping oldest unstarted, deduped against `webLoading`, paused during active `loadWeb`, skipped when hidden/offline, cancelled in `stop()`), with graceful fallback on `SecurityError`/`InvalidStateError`/`QuotaExceededError`.

- Added Web incremental transcript sync and frozen IndexedDB v1 schema/purge infrastructure (Wave 4A-1): switched `Engine` web transcript refreshes to 5 s overlap-window delta queries (`updated >= cursor - 5s`, deduplicated by `id`), cutting 10-tick growing streaming payload bytes by 20.2x on 100-message chats (`241,450 -> 11,940 B`), 99.1x on 500-message chats (`1,183,450 -> 11,940 B`), and 30.3x on 500+new eviction chats (`1,183,560 -> 39,110 B` including reconciliation); added trigger-gated `select('id,updated')` reconciliation (`reconciledLatch`), a ~100 B safety probe with `30s -> 60s -> 120s` backoff for running/active visible chats (paused when hidden, 0 B/min when idle), `old === chat` fast-path in `changedChats()`, Promise-based `replicationReady`, and `Promise.all` in `synchronize()`; froze IndexedDB v1 (`switchboard-web-cache`, `_meta` + `transcripts`) behind kill-switch (`VITE_TRANSCRIPT_CACHE_ENABLED=false` + `localStorage['switchboard.disableTranscriptCache']='1'`) with mandatory boot purge while disabled and wired purge triggers on `signOut`, strict `onAuthStateChange` (`SIGNED_OUT` / `user.id` mismatch), device unpair, and confirmed-sessionless `401`.

- Optimized sidebar rendering, snapshot memoization, and collapsed disclosure unmounting (Wave 3C-2): memoized `DeskModel.sidebarSnapshot(_:)` by `SidebarSnapshotMemoKey` (cutting `SidebarChatRow` builds on 20 unrelated updates from `1,000` to `50` — 0 redundant rebuilds, 20x reduction), extracted leaf views (`SidebarProjectHeaderView`, `SidebarChatTitleView`, `SidebarChatCountdownBadge`, `SidebarChatActivityBadges`) so `@Observable` reads (`activity`, `gitStatus`, `pullRequests`, `handoffPlanCountdownStore`) no longer bypass `SidebarRowsList.equatable()`, updated `SidebarDisclosure` to unmount collapsed project rows after animation (and skip mounting initially collapsed projects), and replaced allocating `.filter` checks in `ChatActivityStore` and `SidebarProjectRow` with `.contains(where:)` / `.reduce(0)`.

- Decomposed `DeskModel` high-churn state into focused `@Observable` stores and decoupled `ChatHistoryView` (Wave 3C-1): extracted `HandoffPlanCountdownStore`, `ProposalsStore`, `DeskAttentionStore`, and `JobsStore` (merging their `changes` publishers into `DeskModel.changes` so Combine consumers stay intact without firing `DeskModel.objectWillChange`), decoupled `ChatHistoryView` from `DeskModel.objectWillChange` via narrow `@Observable` `ChatHistoryState`, extracted `NeedsYouRow` as a leaf view in `DeskView`, and memoized `attentionChats` / `attentionNotices` / `needsYouCount` with O(C + P) pending grouping and `Equatable` `JobLedger` / `DeskNotice` guards.

- Optimized 120 Hz transcript/diff scrolling and secondary view caching (Wave 3B): replaced linear `ranges` scans in `NativeTranscript` and `BubbleLayoutManager.cardRange` with O(log N) binary search, suspended hover updates and debounced `rememberPosition` during `liveScrolling` (flushing on `liveScrollEnded`), cached `.codeLineNumber` labels and used `.longestEffectiveRangeNotRequired` + O(1) run-skipping in `BubbleLayoutManager.drawBackground`, raised `directInsertCharacters` to cover `scrollingSliceCharacters` to avoid O(K²) full-storage copies on upward scroll `prepend`, replaced O(N×M) DP in `ToolCallDiffLines` with common prefix/suffix trim + Myers diff (`Collection.difference(from:)`) + bounded thread-safe cache, moved `commentText` to local `@State` and indexed `commentsByLine` in `TurnChangesView`, added timeline/Markdown/run-index/schedule caches in `SubagentsView`, `JobsView`, and `JobEditorView`, and moved `BrowserProfileStore` loading off `@MainActor` via `.task` in `ProjectSettingsView`.

- Added incremental block-level `NSTextStorage` streaming for `NativeTranscript` and `TranscriptMarkdown` (Wave 3A): removed `sectionSource` from `TranscriptRenderCache.Dependencies` (computing heading section Markdown lazily on click via `.sectionCopyIndex` so open headings stay cached while streaming), eliminated duplicate `MarkdownBlocks.lines` splitting, added `TranscriptPresentation.merge(_:)` to keep `prefixVersion` stable on active-turn item updates without O(N) array scans, patched `NSTextStorage` incrementally from the first diverged block (preserving earlier blocks, text selection, and unchanged working rows) behind the `switchboard.incrementalTranscript` rollback flag (default `true`), and verified 3.91x–4.27x Debug and 7.51x–8.08x Release streaming tick speedups.

- Moved remaining `@MainActor` I/O off-main, added `JobLedger` 200-run archiving, and introduced explicit `DeskModel.boot()` readiness gates (Wave 2C): moved `ChatDirectory` writes/removals (with unchanged-payload skip, bounded `<= 1 s` shutdown flush, and `store.recentMessages`), `ChatEventLog` appends/removals (with bounded shutdown flush), `WikiIndex` builds (ignoring hidden dirs, `node_modules`, `.build`, `DerivedData`, and `Pods`), `DocumentPreviewModel` initial loads/refreshes, and `TranscriptMarkdown.image(at:)` decoding onto dedicated serial `DispatchQueue`s; updated `AppStore.saveTiming` to write raw `timing:<id>` without duplicating split `turnChanges:<id>` while preserving legacy embedded changes; gated `store.saveUsage` behind `usage[id] != snapshot`; archived completed `JobLedger` runs beyond the latest 200 into `scheduled-jobs-archive.jsonl` while preserving `scheduled-jobs.json` v1 compatibility; and added explicit readiness gates / await-on-first-use in `DeskModel.boot()` across `handoff`, `jobStore`->`scheduler`, `remote`, `installations`, `attention`, `pullRequests`, `MailBroker`, and `ChromeSessionImportPolicy`.

- Moved `VerificationQueueObserver`, `DeskModel+SettingsProposals`, and `HandoffPlanHandling` I/O off `@MainActor` with restart-ordering durability (Wave 2B): moved `VerificationHostState` load/save, `host-directives.json` writes, `executor.lock` probes, and `.build/verification/` watchers onto a dedicated serial `DispatchQueue` with `await`-durability and monotonic revision guards against re-entrant read-modify-write, added per-file `(mtime, size, inode)` status scanning, `(inode, mtime, contentDigest)` self-write filtering, and `!=` snapshot publishing, removed duplicate synchronous `HandoffProposalInbox.load` on `@MainActor` in `HandoffPlanHandling` using a `Set<String>` of active proposal IDs, and guarded `remoteSettingsProposals.refresh` behind `current != settingsProposals`.

- Optimized `MobileRemoteHost`, `DeskModel+RemoteSnapshot`, `RemoteAttachmentInbox`, and `RemoteSlideArchive` (Wave 2A): added `Equatable` `RemoteChatCacheKey` caching in `DeskModel.remoteSnapshot` (reusing unchanged `RemoteChat` entries without dropping chats), added monotonic `publishGeneration` guarding in `MobileRemoteHost` so stale network ACKs cannot overwrite newer state with full reconcile on reconnect or device change, added per-chat `publishWeb` caching and off-main serial `DispatchQueue`s for `publishWeb` preparation, `RemoteAttachmentInbox.statuses`, and cached `RemoteSlideArchive.slides`, promoted `RemoteMessage.clip` regexes to `static let`, and switched `MobileRemoteHost` chat/project lookups to `model.chat(_:)`/`model.project(_:)`.

- Added context-budget and early-clarification guidance in `AgentAutonomy`, fixed remote Antigravity/session-model chats to honor `medium` and project default reasoning effort instead of raw ACP `high`, and added a one-click context compaction shortcut at >=65% usage (using Codex `thread/compact/start` RPC or `/compact` on Claude and Antigravity).

- Optimized `BrowserRuntime` CDP session reuse and process checks (Wave 1D-4): reused persistent `self.cdp` connections in `Browser.page_session()` for verified `(port, target, pid, birth)` identities (performing full `page_targets()` re-verification on any error, reconnect, target switch, or listener PID/start-time change) and collapsed `ChromeHost.process_gone()` from two `ps` spawns (`stat` + `lstart`) into a single `ps -o stat=,lstart=` invocation.

- Optimized `ExternalSandboxPlanner` git resolution and `prepare -> submit` boundary handoff (Wave 1D-1): made `locate("git")` lazy in `ExternalSandboxPlanner.resolveGit` with a `(resolvedPath, symlink dev/ino/mtime, target dev/ino/mtime)` cache that invalidates immediately on symlink retargeting or binary changes, and passed single-use prepared boundary state from `prepare` to `submit` in `CodexIntegration` and `ACPIntegration` (discarding and recompiling on any grant, permission, project, route, or MCP change).

- Optimized `ClaudeIntegration` account probing and CLI probe execution (Wave 1D-3): cached positive `probeAccount()` results for cold launches keyed by profile home directory, credential/config file stamps (`.credentials.json`, `.claude.json`, `settings.json`), and optional external credential stamp with a 60 s backstop TTL and immediate invalidation on auth/turn errors, `oauth_token_refresh`, `authenticate()`, and `disconnect()`, and replaced 25 ms polling in `ClaudeProfile.command` with event-driven `terminationHandler` wakeups.

- Prevent long approval cards (`ActionView`) and branch-switch errors (`BranchChangeBanner`) from inflating `NavigationSplitView` and hiding the sidebar/composer/transcript scroll, and show the matched role `askList` pattern (for example `git reset --hard`) directly on approval cards across Claude, Codex, and Antigravity.

- Hardened and optimized `CapabilityLedger` (Wave 1D-2): explicitly set `PRAGMA synchronous=FULL` (fixing macOS SQLite's `NORMAL` WAL default per Decision #2) and `PRAGMA temp_store=MEMORY`, wrapped `sweep()` deletes in a single `BEGIN IMMEDIATE` transaction, added partial index `decisions_presented` for `interruptions(days:)`, and cached the `DateFormatter` in `CapabilityLedger.day(_:)`.

- Optimized `GitCheckpoints` and `GitWorktrees` (Wave 1C-3): consolidated `GitCheckpoints.changes` into a single `git diff-tree -r -z -M --no-commit-id --raw --numstat` subprocess, cached `git rev-parse --git-path index` per `(repoRoot, .git lstat stamp)` with invalidation on worktree change or error, scoped `GitCheckpoints.editedSince` to literal pathspecs on a read-only private index (`read-tree` + `diff` + `ls-files --others`), and enabled bounded parallel checkout (`-c checkout.workers=min(cores, 6)`) on macOS in `GitWorktrees.create` when `checkout.workers` is not configured (validated -27.6% in Wave 0A-2, with clean fallback on config error or timeout).

- Hardened `GitRunner` process lifecycle and added background `git`/`gh` concurrency limiters (Wave 1C-2): switched `GitRunner` to `posix_spawn` in an isolated process group (`POSIX_SPAWN_SETPGROUP`) with `killpg` escalation (`SIGTERM` -> 200 ms -> `SIGKILL` + 500 ms bounded wait), replaced blocking pipe reads with non-blocking `O_NONBLOCK` + `DispatchSource.makeReadSource` (closing fds strictly in cancel handlers), added lock-protected single-resume continuation guards and `.abandoned(pid:)` tracking (`GitAbandonedTracker`, global `maxAbandoned = 8`) surfaced explicitly by mutating commands (`GitWorktrees`, `GitCheckpoints`, `GitStatus.switchBranch`), and added cancellation-safe `AsyncConcurrencyLimiter` pools to `GitStatusStore` (`cap = 4`, per-repo `30s -> 60s -> 120s` timeout backoff, in-flight read coalescing and fail-fast on abandoned repos in `currentStatus(_:)`) and `PullRequestStore` (`cap = 2`).

- Optimized `TranscriptTableWindow` and `MarkdownTable` (Wave 1C-1): cached `displayAlignments` once at `TranscriptTableWindow` initialization instead of recomputing per cell, reused `NSTextField` cells via `makeView(withIdentifier:owner:)` with alignment/font reset, added `MarkdownTable.plainRows` to avoid tab-separated join/split round-trips, and replaced per-cell/per-line regex scans in `MarkdownTable` (`displayAlignments`, `parse`, `cells`, `drawn`, `tabSeparated`) with fast pure-Swift checks and a precompiled link regex.

- Optimized `AppStore` and `ChatSearchIndex` SQLite storage and transcript encoding (Wave 1B): configured WAL writer PRAGMAs (`synchronous=NORMAL`, `temp_store=MEMORY`, `cache_size=-16000`, `journal_size_limit=33554432`, `wal_autocheckpoint=1000`, `checkpoint_fullfsync=OFF`, no `mmap_size`) with read-only `ChatSearchIndex.Reader` PRAGMAs (`temp_store=MEMORY`, `cache_size=-16000`), added periodic/idle `wal_checkpoint(PASSIVE)` (60 s dirty timer + deactivate/sleep/quit flush), cached prepared `sqlite3_stmt` handles with guaranteed reset/clear-bindings and pre-close finalization, cached O(1) `[chatID: (session, archived)]` metadata in `AppStore`, and eliminated duplicate transcript JSON encoding by splicing `.sortedKeys` `itemsJSON` directly into `AgentTranscriptSnapshot` blobs.

- Optimized Claude, ACP, and Codex streaming adapters (Wave 1A): switched `ClaudeWire` to O(N) `JSONLineBuffer`, reused `JSONDecoder` without per-line `Data` copies across adapters, replaced `ACPCodec.decode` encode/decode round-trips with direct `init?(json:)` initializers, made `ACPTurn`/`ClaudeThinkingCapture`/`CodexReasoningStream` delta appends COW-safe, and added nonisolated `OSAllocatedUnfairLock` generation early-drop, O(1) `childToParent` sub-agent routing, and per-chunk `(thread, turn, item, kind)` delta coalescing in `CodexAdapter`.

- Added Wave 0A-1 performance instrumentation and baseline harnesses: non-fatal rate-limited main-thread I/O counters (`Perf.recordMainThreadIO`), passive main-runloop watchdog histogram (`>16 ms` / `>50 ms`), one-shot startup SQLite PRAGMA dumps for `AppStore`/`ChatSearchIndex`/`CapabilityLedger`, sidebar row-build test counter, restored/extended `scripts/perf/` probes (FTS phase breakdown, `wal_autocheckpoint` + `checkpoint_fullfsync` matrix, 100 KB JSONL, `git worktree add`, and Claude session `phys_footprint`), and pinned `fake-indexeddb`/`happy-dom` Web sync and React `Profiler` test harnesses.

- Completed Deep Cleanup Wave 7: restructured `PERMISSIONS.md` (1,362 -> 597 lines, archiving 2026-11–2026-12 rollout diaries to `guides/archive/permissions-history.md`, validating invariants 1–16 and all cross-referenced anchors/paths, and triaging open known gaps) alongside modular splits of `DeskModel`/`DeskView`/`JobsView`/`ChatDirectoryRuntime` and `BrowserRuntime` test reorganization.

- Pruned obsolete Codex `0.158`/`0.159` compatibility branches (`CodexProtocolCompatibility`, `CodexProtocolSurface`, and `scripts/install-codex-cli.sh` reading `currentVersion` dynamically) and added a live no-inference Antigravity handshake compatibility check (`AntigravityCompatibilityTests`, `scripts/compat-check.py`) with a clean skip when the binary is absent in CI (Wave 6B/6C).

- Made the unverified engine version warning (`AgentOperationFailure.versionMessage`) provider-agnostic in Russian and English, and consolidated shared MCP descriptor building (`SwitchboardMCPServers`), line buffering (`JSONLineBuffer`), generated-image scanning (`GeneratedImageScanner`), and history summary normalization (`AgentSummarySource.from(turns:)`) into `ContextCore` across Claude, Codex, and ACP adapters (Wave 6A).

- Removed approved niche features (Wave 5C, D6): the composer `GitActions` popover and commit/PR draft generation (`GitActions*`, `GitGeneration`), `TelegramBridge` / `TelegramNotifier` settings and polling, `ChromeIndexedDB*` / `browser_import_indexeddb` whole-origin IndexedDB transfer (keeping cookie + Local Storage `browser_import_session`, `switchboard_user_chrome`, and `switchboard_mail`), and obsolete demo/validation docs and scripts (`guides/validation.md`, `guides/demo.md`, `scripts/capture-demo.sh`, `scripts/check-demo-browser.py`), while keeping `ArchiveSummaries` routine-mining intact.

- Removed the built-in notch island UI and DeskBuddy (`NotchIslandView.swift`, `DeskBuddy.swift`, `NotchIslandController.swift`, and Settings → General/Notifications notch toggles), extracting `FringeSnapshotSource` so the standalone Fringe app continues receiving identical live chat, approval, sub-agent, and background-task snapshots.

- Retired the native iOS app (`Mobile/`), APNs delivery (`APNs.swift`, APNs UI/Keychain paths in `MobilePush.swift`, `MobilePushCenter.swift`, and `MobileRemoteHost.swift`), `remote_files` project-file reader (`RemoteFileReader.swift`, `RemoteFile`, `supportsFiles`/`publishFile`/`takeFile`), iOS build/install scripts, and the `install_mobile_app` MCP tool in favor of Switchboard Web (`Web/`) and Web Push (VAPID), while keeping Web sync, generated-image `original:` downloads, and historical `mobile:` chat reading intact.

- Hardened `AgentCommandPolicy` with an explicit fail-closed shell decision matrix (`AgentCommandPolicy.decideBash`) across `nono` external boundary, Claude 5-minute OAuth renewal fallback, and no-boundary modes, enforcing fail-closed execution for headless jobs and `Routine operator` during OAuth fallback, removing dead policy helpers, and adding an injectable `ClaudeBoundaryToken` test seam.

- Removed `AskUserQuestion` from the built-in tool allow-list for restricted Claude Code roles (`ClaudeLaunchPolicy.toolList(_:)`, D5): interactive (`Reader`, `Editor`, `Developer`) and headless/scheduled (`Routine operator`) Claude sessions no longer expose interactive question cards and instead ask clarifying questions as plain text in chat per `AgentAutonomy`.

- Consolidated User Chrome (`switchboard_user_chrome`) operational guidance across Claude Code, Codex, and Antigravity into a single localized RU/EN builder (`BrowserGuidance.userChrome(style:language:)`), removing duplicate copies in `ClaudeIntegration.appChromeInstructions` and EN-only `UserChromeConfiguration.instructions` and cutting All-On Developer prompt injection by 19.4%–31.3% (32.0%–37.9% with compressed `AGENTS.md`).

- Modularized shared agent prompt guidance (`AgentAutonomy.Context`, `SettingsProposalInbox.instructions(shellEnabled:)`, `ACPIntegration`, `ClaudeIntegration`, `CodexClient`) into a compact core plus capability-gated addenda (`heavyWork`, `browsers`, granular `switchboardTools` with Antigravity dedup against `AntigravityToolGuidance`, and shell-only boundary/SwiftPM/Postgres rules), cutting minimal-role prompt injection by >=35% across Antigravity, Claude, and Codex while preserving Invariant 10 worker replacement and prompt rebuild on role/settings changes.

- Removed the legacy Claude in Chrome bridge (`--chrome`, `mcp__claude-in-chrome__*`, `ClaudeIntegration.userChromeInstructions`, `ClaudeBoundaryFallback.userChrome`, and `ClaudeIntegration.boundaryCandidate`): all Claude chats with the My Chrome add-on now use Switchboard's own `switchboard_user_chrome` extension server (channel 3) consistently both inside and outside the external boundary, without falling back to the CLI sandbox when the extension is unpaired.

- Removed legacy portable routines (`PortableWork`, `PortableWorkViews`, template library), the old `HandoffSummary` / `HandoffEditor` (`.contextHandoffV1`, superseded by `/handoff` and `/handoff-plan`), and external schedule import (`ScheduledJobs`, `ScheduleImport`, `ScheduleControl.importRequest`), moving `TOMLDecoder` to test-only on `ContextCoreTests` (leaving `ContextCore` with zero external SPM dependencies) while preserving `Chat.handoffOrigin`, `ManagedJob.routine`, and SQLite `handoff:*` rows for safe downgrade.

- Removed the retired print-mode `ClaudeJobRunner` (`~/.claude` external CLI runner), `AgentIntegrationFactory.claudeRunner`, and runtime `ManagedJob.acceptsExternalPolicy` branching (moving `version`, `executable()`, and `mcpArguments()` onto `ClaudeIntegration` while keeping legacy `ManagedJob` decode compatibility); all scheduled Claude jobs run as resumable app-profile chats through `ClaudeIntegration`.

- Collapsed the remote ACP agent catalog (`AgentCatalog`, `AgentCatalogStore`, `AgentCatalogVersionChoice`, `npx` install path, and the "Additional agents" registry card in Settings → Accounts) down to a pinned binary-archive installer (`BinaryArchiveInstaller` + `AgentCatalogProcess`) backed by `AntigravityProfile.pinnedArchive` with SHA-256 verification and zero registry network requests.

- Retired the deprecated Gemini CLI ACP integration (`GeminiProfile`, `AgentIntegrationFactory.geminiProfile`, legacy `session/set_model` / `ACPProtocolSurface.legacyRequests`, `compat-check.py` Gemini entry, and `scripts/audit-gemini-tools.py`) after verifying live that Antigravity `1.5.26` exclusively uses `session/set_config_option`; historical Gemini chats remain readable read-only with safe `defaultConnection` fallback and `JobEngine.gemini` decode compatibility.

- Removed the deprecated Headroom optimizer plugin subsystem (`plugins/headroom/`, `scripts/install-headroom.sh`, `ProviderPlugin`, `OptimizerCompatibility`, `CodexIntegration.providerClients`, and Settings → Advanced → Plugins / route pickers) while preserving backward-compatible `RequestRoute` decoding so historical chats and scheduled jobs with legacy optimizer routes open cleanly as `.direct`.

- Deduplicated per-turn `AgentModelContext` injection across Codex, Claude Code, and Antigravity (`AgentModelContextCache`, `CodexClient`, `ClaudeIntegration`, `ACPIntegration`, `AntigravityTranscriptReader`) and trimmed expired/duplicate prompt rules (`AgentAutonomy`, `ClaudeBoundary`): unchanged turns now omit the repeated model-context block (reducing 20-turn overhead by 95%) while automatically re-sending after model/subagent/language changes, turn cancel/failure, worker restart/cold resume, compaction (`contextCompaction`, `compact_boundary`, `CHECKPOINT`), Antigravity >25% input-token drops, or unconfirmed transcript reads.

## [1.2.0] - 2026-12-19

- Modularized `switchboard_chats` (`ChatDirectoryRuntime/`), upgraded chat search/inspection with Antigravity inline byte-budget shaping, and added `--app-state` read-only Switchboard state MCP tools (`ChatDirectoryRuntime/{server,_common,chats,jobs,projects,usage,ledger}.py`, `ChatDirectory`, `DeskModel`, `ACPIntegration`, `AntigravityToolGuidance`, `AgentAutonomy`): split chat/state logic into lazy fail-soft stdlib modules (keeping host, handoff, backlog, and plan-review tools autonomous in `server.py`), added B-tree turn lookup, `agent`/`project_id`/`offset`/`OR` and `--app-state`-gated `scheduled` filters in `search_chats`, `kinds`/`query` filters with raw `next_before` cursor and `--app-state` metadata enrichment in `inspect_chat`, `--max-observation-bytes 9000` shaping for Antigravity chats, and five read-only state tools (`list_scheduled_jobs`, `get_scheduled_job`, `get_project_settings`, `usage_summary` including optional Claude subagent JSONL scanning, and `query_capability_ledger`) gated strictly to interactive `Developer`/`Operator` chats with secret redaction, non-secret `keychainItems`/`proxyCredentials` metadata (never returning secrets or `mailAccount`), and RU/EN guidance.

- Enhanced `/handoff-plan` `autoAdvance` with planned-restart survival and model + reasoning/effort selection across macOS and Switchboard Web (`HandoffPlanAutoAdvance`, `HandoffPlanHandling`, `HandoffProposalHandling`, `HandoffPlanView`, `HandoffProposalView`, `DeskModel`, `MobileRemote`, `Web/src/protocol/handoffModelSelection.ts`, `HandoffPlanCard.tsx`, `HandoffCard.tsx`): planned app restarts requested by the plan's active uncompleted step (`request_app_restart` or `scripts/request-app-restart.sh`) now preserve approved `autoAdvance` state across restart while keeping unexpected crashes, `Cmd+Q`, expired continuations, unrelated restarts, interrupted launches, and continuation/delivery failures fail-closed; added Model and Reasoning/effort selectors (pre-filled from saved approval or the current chat on the same agent, or explicit "Project default") with backward-compatible `v1`/`v2` step digests, launch-time revalidation (including deferred `.sessionModels` discovery and zero silent fallback), `useDefaultModel` protection on `handoff-plan-auto:` and `handoff-launch:` (note: legacy/frozen `Mobile/` clients cannot re-approve plans that hold an explicit model or effort), and full RU/EN copy.

- Fixed unread badges and notifications remaining stuck after reading a chat in Switchboard Web (`MobileRemote`, `DeskModel`, `Web/src/protocol/commands.ts`, `Web/src/protocol/snapshot.ts`, `Web/src/sync/engine.ts`, `Web/src/pwa.ts`, `ChatView.tsx`, `Sidebar.tsx`): published optional `RemoteChat.unreadCompletionID` alongside `unread`, added a validated `chat-read:<completionID>` remote command that clears the matching unread completion, macOS Needs-You unread notices, system notifications, and held/APNs pushes without clearing newer completed turns (preserving frozen `Mobile/` compatibility), added optimistic read-state tracking with snapshot pruning in Web so unread badges stay cleared across chat switches while reappearing for newer replies, and closed matching delivered Web Push turn notifications (`tag: "turn:<chatID>"`) when reading a chat.

- Added flat JSON-string `steps_json` input and clearer type-mismatch diagnostics to `create_handoff_plan` (`ChatDirectoryRuntime/server.py`, `AntigravityToolGuidance`): Antigravity and other untyped `call_mcp_tool` callers can now pass `steps_json` (a JSON-encoded array of step objects under the same strict schema, registered-project, and 1 MiB validation as `steps`) to avoid nested-array serialization failures, and non-object `steps` entries now report the actual received JSON type (e.g. `got null`) with a `steps_json` hint.

- Fixed auto-archive model triage stalling on Codex summary errors (`AutoArchive`, `ArchiveSummaryRunner`, `CodexIntegration`): resolved legacy/configured Codex summary models against the live Codex model catalog, added ordered fallback across ready triage providers (Codex and Claude) with per-provider failure logging, included Codex `turn.status`, `codexErrorInfo`, and `error.message` in `ArchiveSummaryRunner` failure diagnostics, and removed the duplicate `.autoArchiveTriageV1` case in `CodexIntegration`.

- Added app-owned project backlog MCP tools (`list_backlog`, `add_backlog_item`, `close_backlog_item` in `switchboard_chats`) and Settings → Advanced → Backlog (`BacklogHubConfig`, `BacklogSettingsView`, `ChatDirectoryRuntime/server.py`, `AgentAutonomy`, `AntigravityToolGuidance`): agents automatically inspect both a project's local backlog (`BACKLOG.md`, `docs/backlog.md`, `TODO.md`) and an optional user-configured central backlog hub (including open `inbox` notes and `mode: send` inbox writes for cross-project updates) across Claude, Codex, and Antigravity without needing sandbox folder grants, while keeping read-only roles (`Reader`) restricted to `list_backlog`.

- Hid stale `Paused` / `Auto` badges on finished `/handoff-plan` trackers across macOS (`HandoffPlanView`, `HandoffPlanHandling`) and Web (`HandoffPlanCard`) so completed plans do not appear paused after an app restart.

- Unified active chat display between macOS and Switchboard Web (`MobileRemote`, `DeskModel.remoteSnapshot`, `Web/src/protocol/snapshot.ts`, `Sidebar.tsx`, `ChatView.tsx`, `AttentionView.tsx`, `sync/engine.ts`, `pwa.ts`): removed the `chat.web === true` exclusion so all active macOS and web chats in shared visible projects appear in Web's sidebar, Favorites, Needs You, and PWA badge, expanded `remoteSnapshot` beyond the 20-chat phone cap up to the 60-chat RPC limit (prioritizing approvals, pinned, running, and recently updated chats while keeping chats beyond the top 20 bounded to 4 preview messages and loading full transcripts on demand), synced optional `updated`, `sidebarOrder`, and `unread` metadata for exact macOS sidebar ordering and unread indicators, and excluded hidden/removed macOS projects from remote snapshots.

- Fixed Dark Mode activity spinner visibility and completed a WCAG contrast and color-vision-deficiency (CVD) audit across macOS and Web (`DeskSpinner`, `DeskPalette`, `DeskView`, `AttentionView`, `CommandPaletteView`, `Web/src/styles.css`): replaced AppKit's spinning `NSProgressIndicator` with a native CoreAnimation `DeskSpinner` colored from `DeskPalette.spinner` (≥ 6:1 contrast on sidebar, selection, and canvas in all themes), updated `DeskPalette` and Web CSS theme tokens to meet WCAG AA (≥ 4.5:1 text, ≥ 3:1 UI indicators) across Swiss Zinc, Nordic Mist, and Midnight Slate, added live macOS Increase Contrast (`accessibilityDisplayShouldIncreaseContrast`) and Web `prefers-contrast: more` high-contrast palettes, and added shape redundancy (`exclamationmark.circle.fill`, `xmark.octagon.fill`, hollow/filled/checkmark connection states, and `accessibilityDifferentiateWithoutColor` support) so status indicators never rely on color alone.

- Fixed Antigravity subagent and background task tracking (`ACPIntegration`, `AntigravityTranscriptReader`): added a per-session native transcript watcher during active turns and while subagents or background tasks remain running after a turn (stopping immediately once idle so idle chats never poll), and matched `Task Description:` against recent `run_command` calls so earlier synchronous commands do not overwrite later background task titles or non-shell timers.

- Hardened `ChatServersBar` alignment and label stability above the composer (`AgentServersView`): locked the `Servers:` label to a single line with `.fixedSize()`, aligned horizontal spacing to interface-zoom tokens (`.ui(8)` / `.ui(6)`), and added `NSHostingController` layout tests verifying centered composer-column alignment across wide and narrow window widths.

- Added Switchboard Web parity and macOS `pending`-step editing/skipping for `/handoff-plan` (Stage 2): added backward-compatible optional `RemoteChat.handoffPlan` and plan/countdown fields on `RemoteHandoffProposal` in `MobileRemote.swift` (preserving frozen `Mobile/` compatibility), added authenticated owner remote `queue` commands (`handoff-plan-auto:`, `handoff-plan-pause:`, `handoff-plan-cancel:`, `handoff-plan-stage-next:`) with SHA-256 `planImmutableDigest` validation and `Operator` blocking, built full Switchboard Web parity (`HandoffPlanCard.tsx`, `HandoffCard.tsx` step badge + 5-second countdown with Pause, read-only step review, Resume/Cancel/Stage next, and RU/EN strings), and added macOS popover editing and skipping/unskipping of `pending` steps under the shared exclusive `flock` on `<planID>.lock` (`0600` atomic write `<= 1 MiB`, pausing `autoAdvance` with `planModified` until re-approved).

- Added opt-in `autoAdvance`, per-step SHA-256 digests, a 5-second cancelable countdown, and circuit breakers for `/handoff-plan` on macOS (Stage 1b): users can opt in after inspecting all remaining steps in a read-only review sheet (with `Operator` role blocked), every clean step completion evaluates `HandoffPlanAutoAdvance.evaluate` after capturing `wasStopped` and verifying strict chat idle state, the 5-second countdown with Pause/Launch now controls is visible simultaneously in `HandoffProposalCard`, `HandoffPlanBar` (step and creator chats), the sidebar chat row badge, and macOS notifications, the unified launch gate re-verifies byte-for-byte proposal/step parity and digests synchronously before `.preparing`, and transient vs security-change (`planModified`/`proposalMismatch`/`roleChanged`) vs `boundaryCrossing` pauses follow the explicit resume state machine.

- Added built-in multi-step `/handoff-plan` manual relay workflow (Stage 1a): bundled `Skills/handoff-plan/SKILL.md` (`/` skill suggestion and `/handoff-plan` / `$handoff-plan` / `/project:handoff-plan` invocation), channel-3 MCP tools `create_handoff_plan` and `complete_handoff_step` (`ChatDirectoryRuntime/server.py`, owner-only `handoff-plans/` storage under `flock` with 1 MiB cap and `metadata.sqlite` fail-closed checks), unified `@MainActor` launch gate (`.preparing` -> `.launching` -> `.launched`/`.uncertain` with startup recovery and UI recovery actions), `GitWorktrees` `baseRef` chaining for consecutive worktree steps and unmerged-branch warnings, per-prompt random nonce isolation for previous-step reports, and the macOS `HandoffPlanBar` with step chips, popover details, Dismiss/Restore, Cancel, and manual fallback staging.

- Replaced blocking `review_plan` polling in `/cross-review` with asynchronous chat wakeup (Wave 3.2): `review_plan` now returns `{"status": "pending", "round": N, "wakeup": true}` immediately without blocking the single-threaded `ChatDirectoryRuntime` MCP server, `CrossReview` keeps the active review worker and channel-3 folder alive across app-woken turns and queues one idempotent fixed RU/EN wakeup message per completed or failed round across Antigravity, Claude, and Codex (including `--resume`), and the tracker bar shows live progress with a Stop button while a background review runs between turns.

- Optimized `scripts/verify-project.py` and `scripts/verification_queue.py` (Wave 2): fixed `SlotDisplaced` on same-owner retries after failed/interrupted batches via strict 6-condition `_can_rebind_slot_tx` inside `BEGIN IMMEDIATE`, bounded default `status`/`confirm-live`/`fail-live` stdout to `<= 6 000` UTF-8 bytes (`compactVersion: 1` with caller/slot pinning and `--full`/`--batch`/`--task`, preserving full `schemaVersion: 1` in `status.json`), and added ergonomic CLI flags (`wait --worktree --fetch`, index-free `submit-files` with deduplication and `-r2` retries, `confirm-live --check` with `libproc` PID discovery and post-restart lease checks, and `publish --message`).

- Optimized Antigravity live turn progress (Wave 1B): disabled automatic 60-second AI progress summaries by default (opt-in toggle in Settings → General) while preserving the zero-token live progress bar across macOS and Web (`update_steps` checklist, latest active tool, elapsed timer, and manual Refresh button), and added bounded per-turn session reuse in `ACPGenerationRunner` (`scopeKey`, LRU cap 4, rollover after 8 reuses, 180 s TTL sweep, tombstone release on turn stop, `TurnProgressSessionReuseOff` kill-switch) validated by the 1B.0 caching spike (−55.2% weighted token cost / −68.0% uncached input tokens).

- Optimized Antigravity and cross-provider tool use (Wave 1A): forced `GIT_PAGER=cat` and `PAGER=cat` in mediated `git` under the external boundary (`ExternalSandbox`, eliminating `cannot run less` failures without exposing caller `GIT_PAGER`), added composite `preflight` and `all` operations to `project_diagnostics` with per-section error isolation and an 8 KB UTF-8 ceiling (`ChatDirectoryRuntime`, RU/EN `AgentAutonomy`), added typed RU/EN Antigravity MCP cheat sheets for `switchboard_chats` and `switchboard_mail` (`AntigravityToolGuidance`, `ChatDirectory.Capabilities`, `ACPIntegration`), and added `scripts/audit-gemini-tools.py` for reproducible baseline metrics.

- Fixed native macOS transcript file chips (`TranscriptLinks`): rasterized 2× Retina chip icons across the full 28×28 bitmap, separated folder icons from extensionless file icons, and replaced the thin space (`U+2009`) with a proportional narrow no-break space (`U+202F`) so chip icons stay attached to filenames on line wraps.

- Updated `security find-identity` role handling under the external boundary (`AgentCommandPolicy`, `ClaudeBoundary`, `ACPIntegration`, `PERMISSIONS.md`): bare unquoted `security find-identity` lookups now reach `nono` even when `apple-signing` is disabled so agents can diagnose missing signing access and propose `addPresets: ["apple-signing"]`, and role-denial notices in RU/EN explicitly mention `apple-signing`.

- Increased the isolated `/cross-review` reviewer generation timeout to 600 s across Claude and Codex while keeping 180 s for summaries and 30 s for titles, separated model timeout and output-size error messages (RU/EN), and raised `review_plan` MCP status-poll waits from 15 s to 55 s (with Codex `switchboard_chats` `tool_timeout_sec` raised to 90 s) to cut redundant polling turns while keeping immediate submit-once receipts.

- Improved inactive-chat auto-archiving (`AutoArchivePolicy`, `AutoArchive`, `ArchiveView`, `DeskView`, `ClaudeIntegration`, `CodexIntegration`): added safety guards skipping unread, pinned, active-job, and failed chats, added isolated model triage (`.autoArchiveTriageV1`, reusing the configured archive summary model with offline question/choice heuristic fallback) that holds unfinished discussions open with a sidebar badge and tooltip reason, added configurable inactivity timeout (`1h / 4h / 24h / 3d`), and marked auto-archived chats with an "Auto-archived" filter chip and badge in the Chat Archive for one-click recovery.

- Fixed Markdown callout card layout and SF Symbol icons in the native macOS transcript (`TranscriptMarkdown`, `NativeTranscript`): balanced top and bottom inner padding (12 pt each), header-to-body spacing (6 pt), and outer spacing before following blocks and message footers, and switched callout and checked task-list icons from single-color `paletteColors` to `hierarchicalColor` so inner glyphs remain legible across all callout types and themes.

- Fixed macOS `TurnProgressPanel` and `CrossReviewPanel` popovers collapsing to a narrow 160–180 pt scroll box: both popovers now open at an explicit screen-fitted size (`560×540` and `580×560`, capped via `CompactPopoverPlacement`), keep multiline text unwrapped cleanly, and place `OverlayScrollers` inside the scrolled content so scrollbars stay unobtrusive.

- Added `prepare_handoff` confirmation card support to Switchboard Web and the Mac↔Web remote protocol (`RemoteHandoffProposal`, `RemoteHandoffLaunch`, `handoff-dismiss:` / `handoff-launch:` queue control commands, `HandoffCard.tsx`): staged handoff cards now sync to Switchboard Web (including Needs you indicators) where users can review or edit target project, agent, role, title, prompt, and worktree and explicitly launch or dismiss them with RU/EN localization and zero Supabase schema migration.

- Added a persistent, stage-by-stage `/cross-review` progress tracker across macOS (`CrossReviewState`, `CrossReviewBar`/`CrossReviewPanel`) and Switchboard Web (`RemoteCrossReview`, `CrossReviewCard`) with bilingual RU/EN copy: displays each round's three stages (author draft, isolated reviewer with model/effort and findings summary, and author feedback triage), accepts optional `summary`/`feedback_summary` fields in `review_plan` (stripped before the reviewer), mirrors round artifacts to an owner-only durable folder outside agent grants while preserving per-turn tool revocation on turn stop, survives user interruptions and app restarts, and supports resuming from the saved stage (`/cross-review --resume` or Resume button) and dismissing completed or paused trackers.

- Added live localized turn progress summaries for long-running Antigravity turns across macOS and Switchboard Web (`TurnProgress`, `ACPGenerationRunner`, `TurnProgressMonitor`, `TurnProgressBar`/`TurnProgressPanel`, `RemoteTurnProgress`, Web `TurnProgressCard`): during turns longer than ~45 seconds, Switchboard periodically (~once per minute when new activity arrives) or on manual refresh summarizes thinking, tool calls, and `update_steps` progress in Russian/English using an isolated read-only, tool-free Antigravity lightweight worker (`gemini-helium` at `low` effort, falling back to `gemini-4-hydrogen`/`gemini-4-carbon`), and instructs Antigravity to write `update_steps` checklists in the app's language.

- Upgraded My Chrome (`UserChromeExtension` 1.4.0 / rev 5, `UserChromeRuntime` rev 8, `BrowserGuidance`, Claude/Codex instructions) with text-free `controlsOnly` scanning up to 800 interactive controls (filtering non-interactive ARIA layout roles), inline ARIA combobox `options` snapshots on `input`, and fail-fast `input(action="batch", steps=[...])` for filling up to 15 ref-based form fields in a single turn.

- Optimized Antigravity (`gemini-4-neon`) and cross-provider browser automation (`BrowserGuidance`, `ACPIntegration`, `ClaudeIntegration`, `UserChromeConfiguration`, `BrowserRuntime`, `UserChromeRuntime` rev 7): added localized RU/EN Antigravity instructions and schema-verified parameter cheat-sheets for `switchboard_user_chrome` and `switchboard_browser`, added per-chat `actionId` scoping with rollback-safe SQLite migration and a server-side lease-fence after unknown mutation outcomes, and added paginated compact `read` (`mode="controls"|"text"`) and `find` responses bounded by `--max-observation-bytes` (9,000 B for Antigravity).

- Cleaned up `ProjectVerificationView` to show only the active release slot, waitlist, and active queued/running verification tasks (excluding historical `verified` and abandoned `awaiting_live` batches, capped to 10 in a `LazyVStack`), switched its scroll area to thin `OverlayScrollers`, and improved light-mode surface/border/text contrast with live `AppThemeStore` theme reactivity.

- Serialized project release verification cycles (`needs_live: true`) through a single `release_slot` and FIFO `waitlist` in `scripts/verify-project.py` (`wait`, `release-slot`, `dequeue`) with automatic Switchboard App wake-up (`VerificationQueueObserver`), `executor.lock` restart protection (`readyForRestart`), and RU/EN slot and waitlist controls in `ProjectVerificationView`.

- Fixed the macOS usage limits popover (`AccountLimitsView`) and fixed-height popovers (`FixedHeightPopover`) to use thin overlay scrollbars (`OverlayScrollers`) instead of legacy scrollbar gutters, aligning the usage cards to full popover width and placing the fade-in overlay scroller in the trailing margin.

- Unified the macOS handoff parent/child bars into a single top-pinned `HandoffNavigationBar` rendered above `localHistoryNotice` with identical prefix label, padding, and capsule chip geometry so jumping back and forth between a parent chat and its launched handoff keeps the click target in the exact same spot.

- Expanded `/cross-review` to support Antigravity (`gemini-4-neon`, automatically raising `low`/`medium` effort to `high` while keeping `high`/`xhigh`) as an author with Claude Fable 5.2 High as default reviewer, enabled bundled `cross-review` in Antigravity `/` skill suggestions, added `--author`/`--executor` and `--reviewer` (plus effort) command arguments and conversational `reviewer`/`effort` overrides in `review_plan` across connected Claude and Codex reviewers, and honored explicit reviewer effort in `ClaudeIntegration`.

- Fixed horizontal alignment drift between the search field, project filter chips, and chat cards in the macOS Chat Archive (`ArchiveView`) by moving the pinned search/chips header and chat rows into the same `ScrollView` + `LazyVStack`.

- Separated background task indicators from active agent execution across the sidebar, chat bar, command palette, built-in notch island, and Fringe protocol (`ChatActivityStore`, `SidebarSnapshot`, `DeskView`, `SubagentsView`, `CommandPaletteView`, `NotchIsland`, `NotchIslandController`, `NotchIslandView`, `FringeProtocol`, `FringeLink`), showing a distinct terminal icon and "Chat ready" badge while background commands/dev servers run in an idle chat and transmitting the `background` phase (capability-gated for backwards compatibility) and `backgroundTasks` list to Fringe; also added `.taskCancellation` / `stopTasks` support for Antigravity isolated chat workers (`ACPIntegration`) so running background tasks can be stopped from the task inspector.

- Fixed horizontal width alignment of the search field, project filter chips, and chat cards in the macOS Chat Archive (`ArchiveView`).

- Added Antigravity support to the macOS composer `/` skill suggestions (`AgentID.antigravity`, `Locations.antigravityHome`, `SkillCatalog.antigravityRoots`, `SkillMentionSyntax.plainSlash`, `ProjectSkills.antigravitySources`): Antigravity chats now suggest workspace skills from `.agents/skills` and `.agent/skills` alongside global skills from `Switchboard/antigravity/.gemini/config/skills`, inserting plain `/<name> ` without Claude's `project:` namespace or Claude/Codex-only bundled `cross-review`.

- Added built-in cross-project and task handoff cards (`list_projects` and `prepare_handoff` in `switchboard_chats`, `HandoffProposalInbox`, `HandoffProposalCard`, `HandoffParentBar`, `HandoffChildrenBar`, `AgentAutonomy`): agents in Claude, Codex, and Antigravity chats can stage one or more new-chat handoffs into any non-removed Switchboard project (including sidebar-hidden projects, automatically unhiding on launch, and optionally in a separate git worktree) with an automatic `switchboard-chat:<UUID>` parent-chat link and clickable parent/child navigation, launched only after the user confirms on the in-chat card.

- Added microphone dictation in Switchboard Web (`Web/src/protocol/dictation.ts`, `Web/src/sync/dictationCapture.ts`, `Web/src/sync/engine.ts`, `Composer.tsx`, `NewChatForm.tsx`, `SearchForm.tsx`, `Icon.tsx`, `strings.ts`, `styles.css`) and enabled `create:<project>` voice targets on the Mac host (`MobileRemoteHost.swift`), reusing the existing `dictation:<owner>` Supabase Realtime channel (16 kHz mono PCM16 LE streaming via AudioWorklet with ScriptProcessor fallback) for existing chats, new chats, and archive search, with live partial transcript status, smart draft appending, Escape-to-cancel, and RU/EN localization.

- Added copying a chat ID link (`switchboard-chat:<id>`) and multi-line agent chat reference in Switchboard Web (`Web/src/protocol/links.ts`, `Sidebar.tsx`, `ChatView.tsx`, `Icon.tsx`, `strings.ts`), matching the native Mac app: available from the sidebar chat context menu ("For agents": "Copy chat ID" and "Copy chat reference for an agent") and as a one-click link copy button in the open chat toolbar.

- Improved file uploads and element search in My Chrome (`switchboard_user_chrome`, extension 1.3.0 / revision 4, runtime revision 6): `switchboard_user_chrome_upload` now resolves `<label>` and wrapper file inputs directly, intercepts Chrome's file chooser (`Page.setInterceptFileChooserDialog` + `DOM.resolveNode` + `DataTransfer`) when targeting upload buttons or screenshot `x,y` coordinates without requiring "Allow access to file URLs", supports chunked project-local uploads up to 15 MiB, scans past 200 controls during `find` while marking `read` truncation accurately, propagates exact page error codes, and ships upload usage instructions across MCP, Codex, and Claude.

- Added smooth UI animations across the Web client (`Web/src/components/Sidebar.tsx`, `ChatView.tsx`, `Web/src/styles.css`): animated project chat-list expand/collapse using CSS grid row transitions (`0fr` to `1fr`) with `inert` accessibility, smooth show/hide for the jump-to-latest button, entrance transitions for popovers, mobile bottom sheets, the image lightbox, banners, dock action cards, queue rows, attachments, and view content, subtle button press feedback, and full `prefers-reduced-motion: reduce` support.

- Added remote "Needs you" / Important messages (`BLOCKER:`, `runProblem`, `quotaWait`) support to the Mac remote host (`RemoteAttentionItem`, `RemoteProject.attention`, `RemoteCommand.resolveAttention`, `DeskModel`, `AttentionCenter`) and Switchboard Web (`AttentionView`, `Sidebar` badge, `Workspace` `#/attention` route) with remote "Resolved" action, report chat open/restore via `restoreWebChat`, waiting-chat visibility for approvals and agent questions, and immediate auto-archive catch-up after resolving an attention item.

- Refined the Web PWA for daily iOS and desktop use (`Web/public/sw.js`, `offline.html`, `manifest.webmanifest`, `Web/src/pwa.ts`, `webPush.ts`, `Workspace.tsx`, `theme.ts`, `styles.css`, `vite.config.ts`, `vercel.json`): added `pushsubscriptionchange` handling and foreground key-rotation reconciliation, synced the app icon badge with actual waiting web chats instead of clearing on focus, added a themed bilingual offline fallback screen and deterministic SW build stamping with an in-app "Update available / Reload" banner, added "New chat" and "Find in archive" app shortcuts, synced `<html>` background with the active theme for the iOS status bar, and fixed safe-area top insets for top banners and standalone overscroll behavior.

- Fixed desktop "Needs you → Notifications" returning after Clear and app restart (`AttentionView`, `DeskModelAttention`, `DeskModel`): archiving a chat now clears its `unreadCompletionID`, notices, and delivered macOS notifications; launch cleans stale unread markers on already-archived chats and skips archived, hidden-project, and armed limit-resume chats; Clear (`clearAttentionNotices`) persists acknowledgement of any backing unread completions and removes pending/delivered macOS notifications without disturbing waiting chats; also improved auto-archiving (`AutoArchive`) with a wake-from-sleep catch-up pass, letting unarmed `limitResume` offers auto-archive, and treating Web restore `webSince` as activity.

- Added end-to-end Web Push notifications (VAPID RFC 8292 + `aes128gcm` RFC 8291 encryption on Mac, `supabase/migrations/202612150002_remote_web_push.sql`, zero-config VAPID keypair in Keychain, `MobilePushCenter` Web Push delivery without requiring an APNs `.p8` key, Service Worker `push`/`notificationclick` handlers with app badge updates, and a notification toggle button in the Web client sidebar).

- Added initial installable PWA support to the Web client (`Web/public/manifest.webmanifest`, `sw.js`, `apple-touch-icon.png`, `icon-192.png`, `icon-512.png`, `Web/index.html`, `Web/src/pwa.ts`, `Web/vercel.json`) so it can be installed to the iPhone Home Screen and desktop browsers in standalone mode.

- Changed Web client mobile keyboard Enter handling (`Web/src/components/keys.ts`, `Composer`, `NewChatForm`, `SearchForm`, `Dock`) so plain Enter on touch-first (`pointer: coarse`) keyboards inserts a newline instead of submitting, with `enterKeyHint="enter"` on multiline composer textareas and desktop Enter/Shift+Enter behavior preserved.

- Added remote chat pinning (`pinned`) and auto-archive protection (`keepActive`) to the Mac remote host (`MobileRemote`, `DeskModel`) and Web client (`Sidebar`, `commands.setKeepActive`/`setPinned`), with a long-press (mobile) and right-click (desktop) chat context menu (`sheet-backdrop`/`sheet-header`), Favorites section and lock/pin badges; fixed iOS Safari mobile viewport clipping (`useVisualViewportHeight` `--app-top` without `window.scrollTo` conflict, `.chat > .empty-state` `min-height: 0`, `visualViewport`-reactive `useAutosize`, and `interactive-widget=resizes-content`).

- Fixed read-only scheduled run records (`DeskModel.remoteSnapshot`, `configure`) so they do not publish remote chat settings or accept remote `configure` commands after enabling `.remoteChatSettings` for Claude, and updated `AgentRegistryTests` for the new `.remoteChatSettings` trait on Antigravity and Claude.

- Fixed Web client sidebar open and close animations (`Web/src/styles.css`, `Workspace.tsx`): delayed `visibility: hidden` until after the slide transition in narrow drawer mode while keeping `.scrim` mounted to fade in and out smoothly, and animated wide-mode sidebar collapse/expand via `margin-left` instead of `display: none`.

- Changed Web client routing (`Web/src/components/routing.ts`, `Workspace`) to keep browser history at most one level deep (`root -> current view`), replacing the current history entry when switching between chats, New Chat, and Search and seeding a root entry on direct deep-link loads so a single mobile back swipe always returns straight to the main menu.

- Added reasoning effort selection (`RemoteModelOption`, `RemoteChatOptions`, `DeskModel`, `supabase/migrations/202612150001_remote_effort.sql`), queued-message "Interrupt and send", inline editing and removal (`RemoteCommand.interruptQueued/editQueued/removeQueued`, `QueueList`, `MobileQueueList`), combined single-message batch draining for queued messages (`DeskModel.drainQueue`), and a mobile-browser UX pass for the Web client (auto-opening the chat drawer on empty state, `visualViewport` keyboard height tracking, disabling textarea auto-focus on touch devices, full-width composer popovers, single-row scrollable composer chips, and landscape `safe-area` insets).

- Added an "Also on battery power" toggle under Settings → General → Window & Mac (`KeepAwake`, `SettingsSearch`) so users can enable or disable idle sleep prevention on battery on the fly while preserving legacy `keep-awake.json` preferences.

- Expanded the Archive summary model picker (`ArchiveView`, `ArchiveSummaries`, `SavedState`, `AgentIdentity`, `ClaudeIntegration`) beyond the single Codex option so users can choose any available Codex or runnable Claude model (with automatic migration from the legacy Codex-only toggle and cross-agent `archiveSummaryV1` support in Claude).

- Refined the macOS Chat Archive UI (`ArchiveView`, `AgentMark`): moved Auto-archive and Archive summary model controls into a top-bar Settings popover with an active status dot, consolidated summary queue actions into the header, aligned search (with a clear button), themed project filter chips, and hoverable surface chat cards with provider marks, search snippet bars, compact summary status pills, and hover project paths onto a unified 920 pt column, added an open-chat archive header with a Restore action, and refreshed the Conversation Summary sheet with structured activity cards.

- Added an app-owned IMAP/SMTP mail connector (`switchboard_mail`, `MailRuntime/server.py`, `MailBroker`, Settings → Advanced → Mail) with Keychain-stored App Passwords and per-write Switchboard approval prompts for Gemini (Antigravity), Codex, and Claude chats with "Mail and connectors" enabled, plus approved project `.mcp.json` server support (`stdio` and `http`) in `ACPAdapter`.

- Fixed a brief white strip at the top of the iPhone chat screen during navigation transitions (`MobileRoot`, `MobileChatView`) by keeping the navigation bar `.inline` with explicit `.toolbarBackground(.visible, for: .navigationBar)` and full-bleed `palette.canvas` background.

- Simplified iPhone new-chat creation (`MobileNewChatView`) into a chat-first screen with a header project picker, auto-focused T3-style composer card, and 1-tap role/add-on and model menus (remembering the last used project), and hid empty projects without chats from the main chat list (`MobileChatList`) while keeping them selectable when starting a new chat.

- Refreshed the iPhone app (`Mobile/`) to match Switchboard on Mac and Web: added live theme switching across **System**, **Swiss Zinc**, **Nordic Mist**, and **Midnight Slate** (`MobileTheme`, `MobileSettings` Appearance section, and Sign-In toolbar menu), Switchboard's semantic surface/bubble/syntax/table palette (`MobilePalette`, cobalt-indigo `AccentColor`), Claude/OpenAI/Gemini vector provider marks (`MobileProviderIcon`), an elevated Sign-In card, and a unified `16 pt` T3-style composer card (`MobileComposer`).

- Added in-chat role and model switching (`commands.configure`, `chatModels`, `chatRoles`), full approval scopes (`Allow for turn`, `Allow in chat`), styled popover pickers replacing the last native `<select>` controls (`ChoiceMenu` in archive search and Mac switcher), collapsed-project running spinners, and an in-page image lightbox (`MessageImages`) to the Web client.

- Fixed the Web client's new-chat model selector (`ModelMenu`, `NewChatForm`) jumping to Antigravity when switching to the Claude family whenever both agents publish identical model IDs (such as `claude-opus-5-5`): `ModelMenu` and `NewChatForm` now track and match the selected provider group alongside the model ID (`resolveActiveModel`, `modelGroupKey`).

- Added a Close (`×`) button with Escape-to-close (`.cancelAction`) to the App Settings window (`SettingsView`, `SettingsContent`, `SettingsWindowBridge`), ensured the native macOS window close button stays visible and enabled without mutating AppKit state during SwiftUI updates, and guarded `DeskWindowBackground` against redundant `NSWindow` appearance/background writes.

- Fixed browser cookie import (`BrowserRuntime/server.py`, `RolePolicy`) rejecting per-chat or scheduled-task "Any site" (`*`) permissions under `--import-scope listed`, while continuing to ignore the app-wide "Any site" setting and keeping IndexedDB exact-site only; clarified the RU/EN refusal copy to cover both restricted roles (such as `routine-operator`) and unattended runs.

- Fixed headless Chrome/Chromium PDF generation failing with `bootstrap_check_in … MachPortRendezvousServer: Permission denied (1100)` inside the external boundary (`nono`): when a project enables the `browsers` access set, `ExternalSandboxPlan` now emits a scoped Seatbelt `mach-register` rule for `*.MachPortRendezvousServer.<pid>` while keeping system Mach services and user browser data closed.

- Simplified App Settings and Project Settings (`SettingsView`, `AdvancedSettings`, `ProjectSettingsView`, `SettingsSearch`): added instant RU/EN keyword search with one-click jump, smooth scroll, focus highlight, and cross-window hints in both windows; moved the real notification sound toggle directly into Notifications → Sound (`NotchSoundSettings`), consolidated General appearance/window/Mac settings into tighter cards with collapsible Voice input details, reorganized Advanced into 5 balanced panels (grouping Data, Chat processes, and About under System & data and collapsing verbose Mobile sync/Role reference text), tucked quiet version/installation/catalog details under disclosures in Accounts and Browser, and simplified Project Settings → Command sandbox by keeping the main toggle, dev `.env`, and access sets upfront while collapsing unsandboxed commands, Keychain items, protected proxy secrets, and allowed domains into an Expert settings disclosure with an active-rule counter (`ProjectSandboxMetrics`) and plain-language RU/EN copy.

- Fixed Antigravity sub-agents and background tasks staying marked as running after cancelling the main turn (or worker stop/disconnect) and gated per-task Stop buttons on a new `AgentCapability.taskCancellation` capability (advertised by Claude and Codex, omitted by ACP) so clicking Stop on an Antigravity sub-agent no longer triggers `"The engine does not support this operation"`.

- Simplified the Routines screen and editor (`JobsView`, `JobEditor`, `ScheduledJobs.readableSchedule`, `PointerDisclosureStyle`, `DeskSelect`): replaced raw RRULE strings with human-readable daily/weekday/custom-day schedules, added an All / Active / Paused segmented filter with themed `SidebarHover` / `SidebarRowBackground` interactive rows, single-pass `RoutineRunIndex`, cached `DateFormatter` (`RoutineDateCache`), and collapsible Active/Paused sections, tucked Template Library and Old Schedules behind a top-bar overflow menu, unified the routine detail view into a compact summary strip, collapsible instructions, and paginated run history with inline enable/pause toggle and run durations, and reorganized the routine editor so Name, Instructions, Project/Agent, and Schedule (including clickable weekday pills) stay upfront while infrequent options live under a collapsed Advanced section.

- Added per-routine auto-archive opt-out (`ManagedJob.keepChatsActive`) and automatic protection for chats with unresolved important messages (`attention.open`, including `BLOCKER:` replies and run problems) or open PR alerts (`pullRequests.openAlerts`): each scheduled task can now be configured in the job editor to keep future run chats active during hourly auto-archiving (shown with a lock icon in the routines list and settings card), while chats with open attention items are always skipped by auto-archiving until resolved.

- Added the response completion date and time (`L10n.date`) on the bottom footer row of assistant messages beside the hover copy icon (`NativeTranscript`, `HoverTextAttachmentCell`), appearing on hover over the message while keeping the `Worked for … ›` timing toggle at the top of the turn.

- Fixed non-Codex chat action group labels showing `"Codex actions"` / `"Действия Codex"` in Antigravity and Gemini chats: `DeskModel.receive(.item)` and `openChat` history reloads now stamp the connection's agent name on items without an explicit `agentName`, `LocalHistory.agentName(for:)` maps Antigravity, Gemini, Claude, and unknown non-Codex agents when reading or saving snapshots, `finishScheduledRecord` stamps status notes, and `NativeTranscript` preserves `agentName` on grouped action summary rows.

- Aligned the sub-agents and background tasks strip (`SubagentsBar`) above the composer to the centered composer column (`columnWidth`), framed it as a compact `DeskPalette.surface` tray with a subtle border, live running/stalled leading status indicator, horizontally scrollable chips, and a compact `Show ›` button.

- Aligned the `Servers:` bar above the composer (`ChatServersBar`) to the centered composer column (`columnWidth` with matching inner/outer horizontal padding), and tracked running sub-agents and background tasks (`ChatActivityStore`) in both sidebar project headers and chat rows (as well as Notch Island, restart readiness, and Antigravity worker idle checks) so Antigravity chats running background commands or sub-agents while the main turn is idle show active progress indicators.

- Fixed Antigravity chats not knowing how to propose project access changes (`$SWITCHBOARD_SETTINGS_PROPOSALS`) after a sandbox refusal: `ACPAdapter` now detects `_meta.antigravity.systemPrompt.append` from `initialize`, appends Switchboard's autonomy guidance (`AgentAutonomy.instructions`) plus settings-proposal instructions (`SettingsProposalInbox.instructions`, under the external boundary only) on `session/new`/`session/resume`/`session/load`, and delivers a one-shot `<switchboard-instructions>` update block on resumed or role-switched turns where Antigravity `1.5.26` does not refresh earlier prompt sections, matching Claude and Codex.

- Updated shared Switchboard chat instructions (`AgentAutonomy.instructions`, RU/EN) so agents ask clarifying questions in plain chat text with numbered options and a recommended choice instead of interactive question cards or forms (`ask_question`, `AskUserQuestion`, `requestUserInput`).

- Replaced the legacy moss-green bundle `AccentColor` (`#5C7A4F`) with light/dark cobalt-indigo palette variants (`#4358D6` light / `#5E6AD2` dark) for native macOS `NSMenu` highlights, focus rings, and text selection, and converted `DeskSelect` dropdowns to theme-reactive popovers (`DeskPopoverSurface`) so selected and hovered options dynamically follow Swiss Zinc, Nordic Mist, and Midnight Slate.

- Completed full-app theme coverage across Swiss Zinc, Nordic Mist, and Midnight Slate: replaced macOS system-styled Settings `TabView`, grouped `Form` sections, and `GroupBox` containers with themed `DeskSettingsCard` / `DeskSettingsPage` chrome and window background sync (`DeskWindowBackground`); replaced unthemed native `Picker` dropdowns and segmented controls with themed `DeskSelect`, `DeskLabeledSelect`, and `DeskSegmentedControl` controls across Settings, Project Settings, Archive, Jobs, Account Limits, Handoff, Chrome Cookie Import, and Git PR sheets; unified sheets, popovers, and auxiliary windows (`ProjectVerificationWindow`, `TurnChangesWindow`, `ChatChangesWindow`, `TranscriptTableWindow`, `TranscriptTextWindow`) with live theme updates; and switched remaining AppKit text/drag/border colors (`MessageComposer`, `ComposerDictation`, `TranscriptMarkdown`, `NativeTranscript`, `ProjectHeader`, `ComposerAttachmentsBar`) to `DeskPalette` tokens.

- Updated Web client composer menus and provider branding (`Web/`): removed the redundant project selector from the new-chat composer bar, narrowed web role choices to Developer and Operator (`newChatRoles`), added native-style `RoleMenu` and `ModelMenu` popovers with a segmented provider switcher (`Antigravity`, `Claude`, `Codex`), and added Claude, Gemini/Antigravity, and OpenAI/ChatGPT vector brand icons (`ProviderIcon`) across the composer, model menu, and assistant message headers.

- Refreshed the Web client (`Web/`) with the Mac app's three color themes (**Swiss Zinc**, **Nordic Mist**, **Midnight Slate**) plus automatic system-mode switching (`ThemePicker` in the sidebar dock and sign-in card, persisted in `localStorage` with no flash on load), unified composer attachments into a single paperclip control and in-card `AttachmentBar` (auto-routing audio files to chunked original uploads, compressing photos by default with a one-click **Original** toggle on eligible photo tiles, supporting drag-and-drop and clipboard paste for both, and removing the separate raw file picker), styled message image action bars and audio job status pills, and improved desktop/mobile responsiveness (`100dvh`, `safe-area-inset-*`, `16 px` mobile inputs, touch targets, drawer close button, and T3 Code composer geometry).

- Added built-in hourly auto-archiving of inactive chats (> 1 hour) with a per-chat opt-out and preserved running sub-agents across main-chat interrupts: Switchboard now runs an hourly timer (`AutoArchive.swift`, toggleable via the “Auto-archive after 1h” checkbox in the Archive header) that archives chats inactive for more than 1 hour while skipping busy, queued, approval-waiting, background-working, draft-typing, and protected chats; added a separate “Keep from auto-archiving” checkmark toggle in the chat context menu (`Chat.keepActive`, with a subtle lock indicator in the sidebar); `ClaudeIntegration` now keeps the live CLI process and its running background sub-agents alive when the main turn is interrupted (including via “Send now”), reusing the same process for the next user message; and `ACPIntegration.isWorkerIdle` no longer evicts Antigravity workers while sub-agents are running.

- Fixed archiving unused Codex/`web:` chats and Antigravity CLI restart continuations: `CodexClient.setArchived` now treats Codex's exact `"no rollout found for thread id <id>"` response (and `"no archived rollout found for thread id <id>"` when restoring) as already confirmed for zero-turn chats while failing closed on mismatches and other errors; and `AgentIntegrationFactory.antigravityProfile` now registers `ANTIGRAVITY_CONVERSATION_ID` as its `restartRequester` (`RestartContinuation.antigravityConversationKey`), so CLI-initiated restarts (`verify-project.py install` / `request-app-restart.sh`) automatically queue the post-restart continuation message back to the requesting Antigravity chat.

- Added automatic upload retry with incrementing backoff (up to 5 retries: 1 s, 2 s, 4 s, 8 s, 16 s) in the Web client (`Web/src/protocol/attachment.ts`) for transient Supabase Storage / Cloudflare errors (such as HTTP 520, 5xx, 429, 408, and network drops) during idempotent chunked attachment staging, re-verifying already-stored chunks and `ready` state on ambiguous failures while never retrying command submission.

- Fixed remote chat creation with staged attachments (audio recordings / original images) failing on the first message and leaving empty chats: `DeskModel.createRemoteChat` now applies `RemoteAttachmentInbox.access(...)` before `createSession` (with deterministic receipt ordering in `RemoteAttachmentInbox.swift`), keeping the same worker permission scope between session start and first-turn delivery across Codex, Antigravity, and Claude instead of replacing a zero-turn worker (`no rollout found for thread id`); also fixed `remoteSnapshot`'s default new-chat model to follow the default/lead agent (such as Antigravity) instead of falling back to Codex's legacy `state.model`, and restricted remote model matching to ready agents.

- Redesigned the sub-agent inspector modal (`SubagentsPanel` / `SubagentDetail`) after Zed ACP and T3 Code: sub-agent steps now pair parallel tool calls with their results into collapsible activity cards with ACP kind icons, file location pills, live running/done/failed status indicators, inline diff previews, full block-level Markdown-rendered messages and final reports (`SubagentMarkdownText`, with one-click copy), a styled pill `Stop` button (`SubagentStopButton`), a collapsible task prompt card, a floating "Latest" jump button, and direct chip-to-agent selection from `SubagentsBar`; `ClaudeSubagentTracker` and `CodexSubagentTracker` now attach structured `AgentToolCall` metadata to sub-agent tool steps, and `AntigravityTranscriptReader` tails child sub-agent `transcript.jsonl` files during active turns and preserves full multiline Markdown reports.

- Always-on cross-chat reading and full message output: every interactive chat on Claude, Codex, and Antigravity now automatically receives read-only `switchboard_chats` tools (`list_chats`, `read_chat`, `search_chats`, `chat_outline`, `read_messages`, `inspect_chat`) without per-chat permission or upgrading to Operator (and removed the redundant per-chat "Give access to other chats" menu toggle); `inspect_chat` (`message_chars`, default 4,000, max 50,000) and `read_messages` (`max_chars`, default 3,000, max 50,000) now return full formatted user/assistant messages and accept `switchboard-chat:<UUID>` links.

- Fixed silent Antigravity turn completion on policy refusals, mediated `security find-identity` under `apple-signing`, and live bundle replacement during active chats: `ACPIntegration` now finishes a turn as `.failed` (`stopReason: .refusal`) with a localized RU/EN explanation when an ACP agent returns `end_turn` without assistant output after an app-side refusal (and `ACPTurn` preserves `.rejected` across intermediate `in_progress`/`failed` updates); `AgentCommandPolicy.inspectRestriction` exempts bare unquoted `security find-identity …` from the `security ` deny entry under the external boundary when `apple-signing` is enabled (matching `nono`'s existing mediation allow-list for both Claude and Antigravity); and `scripts/verify-project.py install` / `scripts/build-app.sh` now stage new app bundles into `build/.pending/Switchboard.app` whenever a running `Switchboard.app` declares `SwitchboardStagedRestart`, letting `AppRestartController`'s exit helper swap the bundle only after the running process exits so macOS tools (`actool`) in active chats do not fail with `Operation not permitted`.

- Matched composer geometry to T3 Code (`ChatComposer` / `ComposerSurface`): aligned composer width flush with `TranscriptScrollView.readableWidth`, matched `rounded-2xl` (`16 pt`), subtle light shadow (`dark:shadow-none`), exact `px-4 pt-4 pb-2` (`16 / 16 / 8 pt`, accounting for `NSTextContainer.lineFragmentPadding`), two-line minimum editor height (`46 pt`, cap `208 pt`), `px-2 pb-2` controls bar with `32 pt` primary buttons, and `px-2 pt-2` context strip.

- Compact composer height: moved the provider role-approximation hint (`roleApproximationNotice`) out of the composer card into the role control tooltips (`ChatRoleHelp`), keeping the composer compact while preserving blocking role-refusal errors inline.

- Fixed sidebar chat title text reflow when switching the active chat: `ChatRowTitle` now keeps a constant font weight across active and inactive rows while retaining the elevated active card, tinted provider icon, and higher-contrast foreground color.

- T3-inspired visual layout refresh across all three themes, branch dirty-dot removal, and cleaner question dialogs: removed the orange uncommitted-changes dot next to branches in the sidebar and composer; simplified the composer card with a Variant B ghost microphone button, overridden-only role pill, unified two-column model/reasoning/provider/role popover, and a quiet context bar below the card (workspace, default role, context usage, branch, PR); lightened the native transcript with a single quiet `Worked for Ns ›` header, backgroundless collapsed tool rows, uniform 16 pt user bubbles, horizontal-rule tables, and compact surface changes cards; refreshed the top toolbar (`project / chat` breadcrumb + 4 primary actions) and sidebar (hover-only project actions, elevated active chat cards, and compact single-line chat rows); and updated `ActionView` / `ACPElicitation` to show human-readable mutually exclusive radio option text without numeric prefixes or redundant echoed text boxes.

- Live theme switching across three palettes (**Swiss Zinc**, **Nordic Mist**, and dark **Midnight Slate**): refactored `DeskPalette` and AppKit transcript styling (`NativeTranscript`, `TranscriptMarkdown`, `TranscriptChangesCard`, `TranscriptToolCalls`, `DocumentPreview`, diff viewers, and adaptive syntax highlighting) onto reactive `AppThemeStore` tokens with live `NSApplication.appearance` sync, and added instant theme controls in the sidebar dock, Settings → General, View → Appearance, and Command Palette (`⌘K`) without restarting.

- Fixed phantom running Antigravity subagents blocking `request_app_restart` and triggering false `SubagentWatch` stall alerts: `AntigravityTranscriptReader` now maps each subagent's `"state"` (`"idle"`, `"running"`, etc.) and `lastStepTime` from `manage_subagents(Action: "list")` instead of forcing `.running`, handles `manage_subagents(Action: "kill" / "kill_all")` results and `Subagent <id> has gone idle` system notices, and strips leading `Created At:`/`Completed At:` headers before prefix matching so quoted tool output cannot create phantom subagents.

- Antigravity generated image delivery and adaptive remote previews: `ACPIntegration` now tracks and publishes newly generated images from Antigravity's session brain directory (`<home>/.gemini/antigravity-cli/brain/<sessionID>/`) as inline Markdown image items at turn completion (and reconciles earlier turns in `history`), matching Codex; `ACPTurn` and `AntigravityTranscriptReader` now attach `turnID` to all emitted items so `RemoteSlideArchive` associates slides on live background/web turns; `AgentIntegrationFactory.generatedImagesRoot` resolves both Codex and Antigravity session folders for `RemoteGeneratedImagePreviews` (storing full-quality originals in `RemoteSlideArchive` for Web/iPhone "Download original" when "Accept original files" is enabled); and `RemoteGeneratedImagePreviews.encodePreview` now uses an adaptive per-message budget and multi-resolution quality ladder (`1024px` down to `192px`) instead of a fixed `768px / 22 KB` cap that silently dropped detailed illustrations.

- Faster app quit: `ProcessSweeper.terminate` now polls for early process exit after `SIGTERM` (every 20 ms) instead of sleeping the full 2-second grace period unconditionally (and kills surviving processes together); `UserChromeControl.shutdownIfIdle` uses a sub-second (400 ms) Unix-socket timeout instead of 2 seconds; `DeskModel.shutdown`, `stopPlugins`, and `ACPIntegration.stopAllWorkers` run independent teardown steps concurrently; and `AppDelegate` logs total quit duration in `lifecycle`.

- Upgraded bundled `nono` helper from `0.81.0` to `0.83.0` (verified SHA-256 and vendor Apple signature) and added network-layer proxy credential injection (`Project.proxyCredentials`, Project Settings → Command sandbox): projects can configure HTTPS upstream routes backed by macOS Keychain items (`keyring://`) so agents receive only a phantom token in `envVar` while `nono`'s host-side proxy injects the real secret only for the configured upstream (`--trust-proxy-ca`, enabled only when proxy credentials are configured).

- External boundary (`nono`) XDG environment isolation and Web client project-settings approvals: `ExternalSandboxLaunch` now unsets `XDG_CONFIG_HOME` and `XDG_STATE_HOME` inside the sandboxed process after `nono` starts (via `/usr/bin/env -u`), so tools inside chats resolve `~/.config` and `~/.local/state` against the project's actual grants instead of `Switchboard-sandbox/`; and the Web client now sends the explicit `project-settings` decision marker (and shows "Apply settings" / «Применить настройки») when approving project settings proposals, matching iOS.

- External boundary (`nono`) network proxy filtering: roles without network (`Editor`) can now run under `nono` with outbound traffic restricted to the provider's model API domains (`api.anthropic.com`, `api.openai.com`/`chatgpt.com`/`auth.openai.com`, `*.googleapis.com`) via `network.allow_domain` CONNECT tunnels (no CA required); projects can also configure an optional outbound domain allowlist (`Project.allowedDomains`, Project Settings → Command sandbox) that restricts `Developer` and `Routine operator` traffic under `nono` to those domains plus the model API and pins mediated `git push`/`fetch`/`ls-remote` to `github.com`.

- External boundary (`nono`) speed, teardown, and permission hygiene: cold worker launches are ~2.5 s faster on large repositories by emitting session `.env` denies as Seatbelt regexes instead of triggering `nono` 0.81.0's unpruned directory walk; worker teardown (`ProcessGroupTerminator`) now also stops descendants that moved into separate process groups (such as background Bash tasks); `Routine operator` now enforces its written restrictions under `nono` for Claude and Codex as well as Antigravity (falling back to audit mode only when the boundary is unavailable); linked git worktrees of the Switchboard repository now receive `app_log` and `request_app_restart` via bidirectional worktree verification; project grants now record provenance (`GrantOrigin`: date, source, chat, reason), surfaced in Project Settings and `access-review`; and Antigravity background tasks and subagents now parse native `"args"` metadata (title, command, role, type, prompt), format concise completion summaries, and expose live task log output via `ACPIntegration.taskOutput`.

- Antigravity phone/Web support, per-chat subagent toggle, and `ActionView` layout fix: Antigravity chats can now be started and managed from iPhone and the Web client (`remoteAgent: "antigravity"`, rejecting unsupported roles such as Reader/Editor before session creation); the composer now offers the per-chat "Use subagents" toggle for Antigravity and sends `AgentModelContext` instructions (`invoke_subagent` when enabled) in `session/prompt`; and `ActionView` now wraps long text and bounds tall forms in a vertical scroll view so interactive prompts no longer collapse the sidebar or push buttons off-screen.

- Antigravity and ACP observability parity: `update_steps` tool calls now render as structured plan checklists; ACP shell commands (`run_command`) render with exit-code badges and clean output; empty `{}` diff results and relative `File ../../../../...` titles are cleaned up; `notice`, `compaction_summary_chunk`, and agent-reported chat titles (`session_info_update`, without overwriting manual renames) are surfaced; an incremental read-only tail reader on Antigravity's native `transcript.jsonl` surfaces token usage, context fill, `CHECKPOINT` compaction dividers, subagents, and background tasks during active turns with zero idle polling; and ACP `elicitation/create` interactive forms and HTTPS link prompts are now supported (automatically declined in unattended turns).

- Disk hygiene, storage compaction and ACP history reduction (Stage 8): archiving a chat now releases its git turn-checkpoint refs so `git gc` can reclaim old trees; deleting chats removes unreferenced `handoff:*` rows and startup cleanup prunes orphaned handoffs before compacting; `CapabilityLedger.sweep()` compacts fragmented databases (`VACUUM`) and truncates the WAL; startup utility cleanup prunes expired `dropped-files/` (30 days), stale dead `Switchboard-sandbox/workers/` folders (24 hours), and orphaned `plan-review-*` directories (24 hours); `cleanTemporaryPhotos()` runs off the main thread; archived Antigravity and Gemini CLI (ACP) session files now reduce tool bodies via `reduceHistory`; and `RemoteJournal` caches its processed command IDs in memory.

- Lower RAM footprint, faster startup/turns, and faster remote sync (Stage 7): memory pressure now also evicts cached rendered chat layouts (`renderedChats`), markdown render caches, and secondary remote/web/directory history caches; `AppStore` loads usage and archive summaries via SQLite PRIMARY KEY range scans instead of full-table scanning transcript blobs; `JobStore.load()` skips rewriting unchanged `scheduled-jobs.json` at boot; `git --exec-path` and Codex binary SHA-256 verification are cached by mtime/size; `ChatSearch` fingerprints avoid 15-second full metadata rebuilds while idle; `ActivityCleanup` skips unregistered connections; and `MobileRemoteHost` runs its 5 startup schema checks concurrently.

- Lower UI, GPU and streaming CPU overhead (Stage 6): capped the active-turn loading dot at 24 fps instead of 120 Hz ProMotion, removed the permanent 4 Hz idle history timer in long chats, stopped background pointer tracking and infinite unread hopping in the notch island, eliminated O(N) full-history scans on every 75 ms streaming tick via `prefixVersion`, removed duplicate image regex/stat work per composer keystroke, detached the root window/settings wrappers from full `DeskModel` publishes, and kept `projectFolderMissing` / `remoteSnapshot` off the main thread.

- Lower Mac memory, idle CPU and battery load (Stage 5): idle per-chat Codex and Antigravity/ACP workers are now evicted after 8 minutes or past a 4-worker cap (and stopped on archive/delete or memory pressure, matching Claude's tightened 4-worker / 8-minute pool); background Python helpers (`BrowserRuntime`, `UserChromeRuntime`, `SandboxRuntime` relay/host) use event-driven blocking/`kqueue` instead of 1–17 Hz polling loops and My Chrome's coordinator stops when idle on app quit; "Keep Mac awake" pauses automatically on battery power and resumes on external power; `ProcessSweeper` skips extra syscalls and copies for unrelated macOS processes.

- `inspect_chat` now reads Antigravity transcripts from Switchboard's isolated Antigravity profile and falls back to Switchboard's saved transcript snapshot when an agent's own transcript file is unavailable (such as Gemini CLI or pre-isolation ACP chats), so chats on Claude, Codex and Antigravity can inspect Antigravity/ACP history.

- Lower idle CPU and main-thread overhead: project folder existence checks are cached off the main thread instead of hitting the filesystem on every sidebar render, settings proposal polling runs off the main thread with adaptive idle intervals, browser activity monitoring skips work when the browser is disabled or idle, and managed Chrome / agent server monitors slow down or pause when idle.

- Instant switching between recently opened chats: warm chats render on the first frame without a loading-spinner flash, unchanged idle chats skip redundant engine history reads, snapshot encoding in `openChat` runs off the main thread, rapid chat clicks cancel stale history reads, and post-connect history backfill yields to interactive opens.

- Faster message sending and lower background CPU: Switchboard now talks to the My Chrome coordinator directly over its local Unix socket instead of spawning `/usr/bin/python3` on every send and every 6-second tab poll, and takes the pre-turn git checkpoint concurrently with session setup.

- Faster app launch: the window opens as soon as local state is loaded (~1.2 s instead of ~15 s) while agents connect concurrently in the background, archive summary recovery writes only changed records in one batch, Claude no longer runs `auth status` twice at connect, limits refresh asynchronously, and non-launch agents no longer connect at startup for archived-only chats.

- Stopping a running Antigravity or Gemini CLI (ACP) turn and using "Interrupt and send" on a queued message now cancel the active turn instead of failing with an unknown-request error.

- Scheduled tasks can run on Antigravity and Gemini CLI. Antigravity runs them inside Switchboard's external boundary without prompts (the Routine operator role included, with its restrictions enforced), refusing anything that would need a click; Gemini CLI can act only with an unrestricted job role.

- Agents can move a scheduled task between Codex and Claude Code on the user's request with `schedule-control update --engine`, together with the new model and effort; the route resets to direct and the Claude consent is cleared.

- Antigravity (ACP) chats now receive Switchboard's app-owned `switchboard_chats` tools (`request_app_restart`, `app_log`, `project_diagnostics`, `inspect_chat`, `install_mobile_app`) under the same per-project and role gates as Claude and Codex, routed through the MCP relay under `nono`.

- Antigravity (ACP) chats now receive Switchboard's agent browser (`switchboard_browser`) and, when the My Chrome add-on is enabled, the paired user Chrome (`switchboard_user_chrome`), running outside the `nono` boundary through the MCP relay for Developer chats and directly for Operator.

- Show Google sign-in after Antigravity profile isolation and when a resumed ACP chat requires authentication.

- Antigravity Developer chats now run in Switchboard's `nono` external boundary with a dedicated Switchboard profile (separate from `~/.gemini` and the login Keychain), removing routine command prompts while enforcing project roots, `.env` protection, mediated commands, and Developer's command deny/ask lists.

- Antigravity and Gemini CLI chats accept the Operator role: Switchboard allows each action the agent asks about by itself, once per request, and records it in the access ledger. Reader, Editor and Routine operator stay refused.

- When the selected agent cannot run with the chat's role (for example Antigravity with Operator), the composer says so in red and blocks sending instead of showing an approximation notice and failing after Send.

- New Antigravity chats start on Gemini 4 Neon with Medium thinking unless you save another default.

- The usage popover shows the Google AI subscription limits for Antigravity (5-hour and weekly windows per model group). Settings → Accounts no longer lists the superseded Gemini CLI unless it is installed or has chats, a chat whose role the agent cannot run with says to choose another role, and the nightly compatibility check reports Antigravity releases.

- Google Antigravity as an agent: Settings → Accounts installs Google's official CLI (pinned build 1.5.26, checksum verified) into Switchboard's own folder and signs in with Google, so chats use Gemini models on a Google AI Pro or Ultra subscription. It uses the Mac's shared Antigravity profile and runs with the Developer role only.

- Run `/cross-review` in a Claude or Codex chat to refine a plan through two or three reviews from the other provider.

- Builds and their verification temporarily ignore high CPU load until December 8, 2026 at 15:07 Warsaw time.

- Web and iPhone messages can be up to 1,000,000 bytes instead of 32,000, so long transcripts fit (needs the `202612070001_remote_command_text.sql` migration).

- On iPhone, copy an individual quoted block or a sent message with one tap.

- iPhone and web chat histories show previews of received photos, including in recent iPhone-created chats opened in the browser.

- Mac chats show clickable previews for image originals received from iPhone and web clients.

- The iPhone attachment picker now labels the Files button explicitly in new and existing chats.

- Starting a web chat highlights the project selected in its composer.

- Mac and iPhone chats can share original slide files and show transcription progress by recording ID.

- The Fn + Space dictation shortcut is temporarily turned off; the microphone button still starts dictation.

- iPhone chats can attach original files for a sharing Mac to receive into a chat-specific folder.

- Web chats can download versioned slide originals and display Mac transcription receipts.

- Web chats can stage an audio recording or original image when the Mac advertises attachment protocol v1.

- The iPhone app can restart Switchboard on the Mac (Settings → Mac): the Mac restarts once every chat is idle, as with "Restart after tasks finish". Needs the new Supabase restart migration.

- Running Codex commands, such as a development server, appear in the chat’s background tasks and can be stopped there.

- When a plugin built into the Claude CLI refuses a tool call (for example the privacy plugin), the chat shows a notice that names the plugin and says the role and project settings do not affect it; the notice is also saved in the chat's events.

- Esc stops voice dictation and keeps the dictated text; a second Esc removes that text.

- Place the Mac dictation button between context usage and Send.

- Align the iPhone composer controls and show a single stop button during dictation.

- Dictate into the iPhone composer through your online Mac using a private Supabase voice channel.

- The "Node.js was not found" error for agent CLI installation now suggests the LTS Homebrew formula `node@24` instead of `brew install node`, which follows non-LTS releases and has no Corepack.

- Voice dictation in the message field: the microphone button or Fn + Space starts it, pressing again or Return stops it, and the words appear at the caret, dimmed until a phrase ends. It uses the speech service of Claude Code with the app profile's Claude sign-in. Settings → General → Voice input has the language, a switch for the button and a connection check. macOS asks for microphone access on first use.

- Under the external boundary, the Developer role can read its project's `.env`, `.env.local`, `.env.development*` and `.env.test*` files, so apps that need them can start. Access is read-only and can be turned off per project in Command sandbox settings; other `.env.*` files, such as `.env.production`, stay closed.

- The iPhone app shows messages in full instead of cutting them at 2,000 characters, and "Show earlier messages" opens up to the latest 60 messages of a chat. For this, the Mac sends the full text of the chats in the phone's list to the cloud; it is removed when a chat leaves the list.

- On the iPhone, an approval can be allowed for the rest of the turn or for the chat where the Mac's own card offers that, and requests of up to 32,000 characters can be approved (8,000 before).

- From the iPhone, a chat can take any role the Mac's composer offers, including a role above the project's default such as Operator. Add-ons stay within the project default.

- Folder lists in project settings and Folders for every project show the full path instead of cutting its middle, and mark folders that no longer exist.

- Saved folder grants the external boundary skips (missing or credential folders) appear as an amber warning instead of an error; the notice names the project and says how to remove a stale path.

- The composer's `/` skill list also offers the chat project's skills (`.agents/skills`, `.claude/skills`), inserted as `/project:<name>` in Claude chats and `$<name>` in Codex chats.

- Cancel all waiting archive summaries in one action while keeping active and completed summaries.

- The archive runs up to two GPT-6.2 Sol summaries at once when Switchboard and the Mac have spare capacity.

- The archive can use GPT-6.2 Sol on Codex for upcoming summaries, including conversations archived from Claude.

- The chat archive list holds at most 100 chats at once and moves that window while you scroll, so long archives stay light.

- A pending restart lets the active archive summary finish and resumes queued summaries after relaunch. The restart menu names the archive chat.

- The composer’s model menu lets you turn subagent delegation on or off for each Codex or Claude chat.

- After the nightly check switches to a newer verified Codex release, Switchboard restarts once every chat is idle, so all chats use the new version.

- The composer's model list stays open while you choose a model, a reasoning level or a default for new chats, and closes on an outside click or Escape.

- After a nightly Codex update, new and changed chats keep working on the running Codex version until the next reconnect instead of failing with “The Codex version changed”.

- The Claude model menu offers Opus 5.5 and Fable 5.2; Sonnet 5.5 moved to previous generations. The Maximum reasoning level is hidden for every Claude model.

- The navigation sidebar and file inspector keep fixed widths, and open file panels no longer carry over between chats.

- The verification queue fast-forwards the local branch after publishing a verified commit and preserves unrelated local edits.

- Explicit chat or task instructions about delegation and executor models override Switchboard’s standing defaults.

- The chat composer features GPT-6.2 Sol and Astra and groups other GPT models under Previous generations. Its reasoning menu hides Ultra and Max for GPT and Maximum for Claude Opus.

- The context handoff arrow opens a new chat with the source settings and sends the summary in one action. Paused work stays paused, and the handoff editor remains available. Cancel stops preparation immediately in either flow and discards late responses.

- Under the external boundary, `git hash-object --stdin` is refused at once with the reason and the file route, instead of hanging when another mediated command feeds it (nono 0.81.0 keeps that pipe open).

- Claude applies role restrictions to quoted and path-qualified command names and can open the three project env templates under the external boundary.

- Claude chats start the response timer once the external sandbox is ready, so preparing large projects no longer consumes the time allowed for the first reply from the CLI.

- Under the external boundary, Claude and Codex agents and the commands they run can no longer read or write project `.env` and `.env.*` files in any granted folder, including files created later and nested folders; `.env.example`, `.env.sample` and `.env.template` stay readable.

- Claude chats under the external boundary can read a Keychain item granted to the project with the exact `security find-generic-password` command, as Codex chats already could; every other `security` command stays refused.

- The web client and the iPhone app explain when they cannot reach the Mac (Switchboard on the Mac asleep, closed or offline) or the Switchboard server, and that new commands wait until the Mac is back.

- New "Docker (daemon socket)" access set lets sandboxed agents reach the Docker daemon (docker, Testcontainers) while ~/.docker stays closed; a folder grant that the sandbox still blocks is now reported in the chat.

- Project rows show a spinner while agents are working, and the tooltip lists the running chats even when the project is collapsed.

- The agent browser no longer takes focus, leaves a full-screen video or brings Switchboard to the front: it starts in the background, reuses a blank tab instead of opening new tabs and windows, and quits about 90 seconds after the last tab closes instead of relaunching for every page.

- Scheduled routines skip an empty pre-run check without reading quota and retry an unavailable quota read before waiting.

- New chats get a short local title if AI naming fails. Codex title generation waits up to 30 seconds for the model response.

- Shorten scheduled task instructions and check imported browser sign-in only when the task needs the site.

- Codex chats opened right after their run starts (for example scheduled routines) no longer show "list_turns is not supported yet": the history read waits briefly until Codex has indexed the chat.

- GPT-6.2 Sol is the new default Codex model: the app default, project defaults and routines that used GPT-6.1 Sol move to it once, and GPT Astra orchestrators delegate to it.

- GPT-6.2: GPT-6.2-Astra chats get the orchestrator role like GPT-6-Astra, and Codex 0.169.0 chat histories open (they are read in pages when the engine refuses a full read).

- My Chrome: closing one tab or revoking one chat no longer cancels browser operations running in other tabs and chats.

- My Chrome resumes tabs already controlled by the same chat and identifies the owning chat when a tab is busy. Release a managed tab from the control on the right side of its chat or from the Chrome extension popup to keep the page open.

- My Chrome marks pages under agent control with a warm orange outline and a badge with a soft shadow below it. A separate pointer shows agent mouse movement.

- Explain saved access to missing folders and refresh both providers’ effective sandbox grants when those folders appear.

- Routine run history loads in pages of 40 and collapses consecutive "nothing new" skips into one card with the last check time, so long histories scroll smoothly.

- Open a shell code block in Terminal from its header: the commands wait at the zsh prompt in the chat's folder and run only after Return.

- Always show the copy button beside answer section headings, so it no longer blinks while scrolling.

- Distinguish permission refusals from SwiftPM nested-sandbox startup failures while preserving the external boundary, including current developer guidance in resumed Codex chats.

- Tell agents the app-selected model on every turn, keeping orchestration guidance current after model switches.

- Select reasoning effort from a dropdown for Codex and Claude scheduled tasks, using the selected agent’s available levels.

- Choose Codex task models from a dropdown using the connected agent’s model list.

- Separate old schedules from routine tasks, default to enabled tasks, add project filters and an enabled/paused switch and a dedicated run history tab with compact controls matching the app chrome and smooth tab transitions.

- Copy archived chat IDs and agent references from the archive card context menu without restoring the chat.

- Preserve Claude sign-in scopes under the external boundary so authorized mail and other claude.ai connectors can load.

- The nightly test run skips nights on battery power (the status keeps the last result) and keeps the Mac awake on AC power, so sleep no longer causes false failures.

- Agents in any project with the Apple code signing access set can install their signed iPhone app on your iPhone through the `install_mobile_app` tool, also under the external boundary; an app ID stays with the first project that installed it.

- Claude chats fall back to the CLI sandbox for about 5 minutes per sign-in token instead of about 25: the boundary now needs 10 minutes of token lifetime instead of 30.

- The Switchboard Chrome extension can click by screenshot coordinates, double-, triple- and right-click, type into the focused field, press key chords, scroll at a point, zoom screenshots, set selects and checkboxes, read form values and errors, and act inside same-process frames. Reload the extension in `chrome://extensions` after updating.

- Claude chats with the My Chrome add-on now run under the external boundary: they reach your Chrome through the paired Switchboard extension instead of falling back to the CLI sandbox with approval prompts. Without a paired extension the notice names the setting to fix.

- Fix "Find with agent" chat search running on Codex instead of Claude, and stop rewriting unchanged app state and usage rows to disk.

- Fix chats being unable to open a screenshot dropped from its floating thumbnail or the Desktop when macOS hands it over through the SwiftUI drag cache.

- Fix sandboxed Codex chats being unable to open dropped screenshots and mobile photo attachments without a separate folder grant.

- Codex sub-agent steps no longer stop with "Could not read sub-agent steps … is empty" when they are read right after the sub-agent starts.

- Simplify Chrome setup with visible code entry, profile discovery, one saved-profile list, automatic status updates, and clearer extension guidance.

- Keep browser connection code entry readable at larger interface sizes and make disclosure headers clickable across their full row in all settings tabs.

- Fix Chrome profile names saved in the extension not reaching Switchboard's connection picker.

- Release the installed verification build after live checks finish, without waiting for publication; record failed live checks explicitly with `fail-live`.

- Sub-agent chips above the message field are as wide as their names instead of stretching to a fixed width.

- Codex sub-agent calls in the chat look like Claude's: the task is the title, the model is a chip beside it, and the action (start, message, wait) is the note. Claude sub-agent calls show their type as the same chip.

- Under the external boundary, git takes a Keychain password only for `github.com`: a changed remote, URL rewrite or proxy in the repository can no longer make the credential helper answer for another site. Remotes on other hosts get no password there.

- The iPhone app names the agent of Claude chats too ("Agent: Claude"), as it already did for Codex chats.

- An access request for settings the project already has now tells its chat that nothing changed and to report the real refusal, instead of asking it to resend the request.

- Keep iPhone notification completion callbacks on the main thread to prevent a crash when opening a push notification.

- Add optional native iPhone push notifications sent by the Mac through APNs, with private default text, away detection and withdrawal of resolved requests.

- Fix GitHub CLI in chats under the external boundary: `gh pr checks` and similar commands find the login and may start git; an access request file the app cannot read now tells its chat instead of disappearing.

- Codex sub-agent calls appear in the chat as cards named by their action (start, message, follow-up task, resume, wait, interrupt, stop, list) with the task on one line; long summaries in the sub-agents panel are cut to one line.

- Fix invisible text after pasting it right behind an image in the message field.

- Fix Codex 0.167 sub-agent steps: Switchboard reads a running sub-agent's history page by page instead of failing with "list_turns is not supported yet", and stopping a single sub-agent works again.

- Developer chats with Apple signing access can install the verified Switchboard iPhone app through a fixed app-owned tool without leaving the external boundary.

- Review and apply project access requests from iPhone chat cards through the existing remote database, without push notifications.

- Fix iPhone builds by excluding a desktop-only chat extension from the shared mobile source.

- Codex chats under the external boundary run commands in a non-login shell, so `git`, `gh`, `pgrep` and `security` go through the boundary's mediation again (private `git fetch` and `push` work); PATH additions from your `.zprofile` and `.zshrc` no longer apply there.

- A Terminal button in the chat toolbar (Control-Command-T) opens a terminal window in the chat's folder or worktree; Ghostty, iTerm, Warp and Terminal are supported, and the last choice is remembered.

- Under the external boundary, git gets the Keychain only for `push`, `fetch` and `ls-remote` (with the repository's hooks, aliases and credential helpers switched off); other git commands run without Keychain or network, `git pull` and `git credential` are refused with the route, and `gh` refuses `auth token`, extensions and aliases. Your global git identity stays in effect. Rollback: `defaults write local.daniil.switchboard ExternalBoundaryGitNarrowingOff -bool YES`.

- A project can be granted named Keychain items (Project settings → Command sandbox → Keychain items, or an agent's access request with `addKeychainItems`, applied once on its card): under the external boundary the project's scripts read just those items with `security find-generic-password -s <service> [-a <account>] -w`, and the item's secret becomes readable by that project's agents. The rest of the Keychain stays closed: the Apple signing set no longer opens the whole Keychain to `security` and only lists signing identities; every other `security` call is refused.

- Prevent access-request boundary warnings from pushing the sidebar and composer outside the window.

- An access request that adds a trusted command now warns, before Apply, when the project's chats run under the external boundary: the command would still run inside it (with the access set that would help, if one does) or would move the chats off the boundary; after Apply such a chat is told not to retry the same step.

- A project's own skills (`.agents/skills/*/SKILL.md` and `.claude/skills/*/SKILL.md`; the same name in both: `.agents/skills` wins) are available in its Claude chats as `project:<name>` and in its Codex chats by name, read-only and from one folder. Only skill folders are exposed (no settings, hooks, commands or MCP servers from `.claude/`); a skill that links outside the project or whose front matter declares anything beyond its name and description (such as `allowed-tools` or `hooks`) is left out. A skill added or removed shows from the chat's next message.

- Each chat writes access requests into its own folder, so the app knows which chat asked and continues it after Apply or Reject even when the request names no chat; a request whose chat is unknown says so.

- Codex chats apply the same trusted-command check as Claude before using the external boundary, get mediated `pgrep` there, and show a notice in the chat when they fall back to the Codex sandbox for a reason you can act on.

- Access request cards label removals explicitly, and agents are told the length limit of the reason text.

- Keep the sidebar and message composer visible when opening a chat with a project access request.

- Fix git under the external boundary: the mediated command now runs the real git binary instead of Apple's `/usr/bin/git` shim, which could not start there.

- Every chat's instructions now say what to do after a refusal: no workaround; use the app's own tool, or send one access request and continue the rest of the task. Claude's refusals for role-forbidden commands, unattended runs and roles without a shell name that route too.

- An agent's access request now appears as a card in the chat that made it; after Apply or Reject that chat gets a message from the app and continues the task. Codex chats under the external boundary can send these requests too.

- Chats working on the Switchboard project itself get two app-owned tools: `app_log` reads the app's log and `request_app_restart` requests the restart after a build, so these chats no longer need `log show` or the restart script, and the verification queue also runs under the external boundary.

- Configure chat tools before creating a Codex conversation so its first message does not try to resume an unsaved thread.

- Allow deleting a Codex chat when the agent confirms its saved conversation is already absent.

- Fix Codex configuration loading when referenced chat inspection disables the duplicate diagnostics server.

- Let Codex inspect Switchboard chats explicitly referenced by the user, using the same scoped chat tools as Claude.

- Claude Developer chats now run under the same external OS boundary as Codex: commands and edits inside the project's settings run without prompts, a path outside is refused with the way to request it, and a chat that cannot use the boundary says why once and keeps the CLI sandbox with prompts.

- Update Claude Code compatibility to 2.1.322, add Fable 5.2, and remove Haiku suggestions while preserving existing model selections.

- Quit the agent browser after a scheduled run when only blank tabs remain, so a browser launched for a sign-in transfer no longer stays open after a run that never used it.

- Keep text pasted immediately after an image chip visible in the message composer.

- Defer scheduled routines when provider quota is exhausted, resume the same run after recovery, and release its idle agent browser while waiting.

- Render Codex sub-agent calls with structured activity chips and keep long sub-agent summaries on one line.

- Important run warnings now link directly to their scheduled task, and failed runs without chats explain where to inspect and retry them.

- Scheduled chat tasks now accept and deliver prompts enriched with precondition output instead of rejecting them as invalid.

- "Open in editor" in the change windows is disabled with an explanation when the file is no longer on disk, instead of doing nothing.

- Add Settings → Advanced → Folders for every project: folders added there apply like a project folder to Developer and operator chats and scheduled jobs in every project (Claude and Codex), never to Editor or Reader; the home folder and the app's data folder are refused.

- Claude chats no longer ask about sandboxed shell commands that contain a backslash; a command leaves the sandbox only with the CLI's own flag, and then only trusted project commands run unasked.

- Record why Claude's permission answers were given (for example a deny-list hit, a sandboxed command, or a request to leave the sandbox with the trust check's reason) in the permissions ledger, and count denied commands an agent retried in the same turn.

- Trusted project commands accept more everyday shapes without a prompt: reading a log the same command just wrote with `cat`, `grep`, `sed -n` or `wc -l`, `date`/`pwd`/`printf`, and a `cd` to the chat's own project (also `"$(pwd)"` or `"$(git rev-parse --show-toplevel)"`) before its scripts; a `cd` anywhere else and every other substitution still ask.

- Switch the provider of a new chat with a Claude/ChatGPT toggle beside the model chip, and show each chat's provider mark in the sidebar.

- Offer native session approval for Codex commands when supported by the engine.

- Load the history of a Codex chat that exceeds the message size limit in pages instead of showing an error.

- Allow Swift compiler macros to run inside the external command sandbox while keeping its OS boundary enforced.

- Run Codex chats with a shell inside an external OS boundary (the bundled nono helper): the project, its declared folders and preset caches work without command approvals, everything else is denied; signing, GitHub and git commands get the Keychain through the broker; app browser and diagnostics stay outside the boundary.

- Resume long Codex chats whose full history exceeds the message size limit.

- Skip an oversized Codex message with a chat notice instead of disconnecting the chat's process.

- Resume Codex chats in isolated processes when their role permissions change.

- Check bundled Python entry points and record command approval cwd coverage.

- Clear Claude warm ownership when background work wakes.

- Relocate project sessions and archive removed projects.

- Deliver session-scoped generated image previews to native and web chats.

- Preserve task ownership and restart boundaries in verification guidance.

- Distinguish main browser access from isolated agent sessions.

- Add bounded DOM inspection and accurate browser tool effect hints.

- Render character tables and provide unwrapped drawing windows.

- Show native project verification status.

- Count waiting chats once on the Needs you page and badge.

- Add an explicit verification queue with isolated task snapshots and contained executor locks.
- Recognize Codex browser tool approvals and offer chat-scoped consent using the correct protocol metadata.
- Count distinct approval prompts, clarify permission outcomes, and revoke failed browser chat grants.

- Share conservative project command matching across providers and explain unsupported Codex command exemptions without broadening file access.

- Select leased Chrome tabs for pointer and key input, focus text fields, and let observed JavaScript dialogs yield the command queue without replaying input.

- Let Codex chats control regular Google Chrome through a paired Switchboard extension, with per-chat tab ownership and the My Chrome permission.

- Simplify regular Chrome setup with connection status, one connect action and technical IDs hidden in details.

- Recreate expired Chrome tab groups before opening a new tab, without retrying browser mutations.

- Keep regular-Chrome control responsive to transport failures, preserve other tabs on detach, and prevent replay after a stalled operation.

- Isolate Codex Chrome-worker approval resets and disconnects, and preserve background children after their parent turn completes.

- Route Codex sessions through their owning provider or isolated Chrome process and preserve scoped browser access.

- Show Codex subagents with readable names, live steps, tool results, reports and individual stop controls.

- Support photo attachments, paste and drag and drop in the first message of a new web chat; prevent file navigation across all web screens.

- Prevent web photo drops from opening the image; accept file-item and image-URL drops and Windows copied photo files without an image MIME type.

- Web chats accept photo drag and drop and clipboard image paste (including Windows Ctrl+V), using the attachment picker’s previews and cloud delivery.

- Add photo attachments to the web composer using the mobile cloud delivery protocol.

- Coding chats gain project-scoped load, build-task and app diagnostics, plus a shared app verification workflow.

### Changed

- New Codex chats default to GPT-6.1 Sol. Existing installations adopt the app default once; saved chat and project model choices and later changes to the app default are preserved.

### Added

- Test stable Codex updates in isolation before switching the managed CLI; account settings explain when an unverified version prevents connection.
- Web client chats: the sidebar marks chats started in the web client with a Safari icon and the window subtitle says "started in the web client"; `switchboard-chat:web:<ID>` references now work with `inspect_chat` and `scripts/chat-lookup.sh`.
- Sidebar: "Remove project from list" is now "Hide project"; while projects are hidden, a button next to "Projects" lists them and shows any of them again with its chats, without adding the folder again.
- Chat servers: a "Servers" line above the composer lists the servers the chat's agent started (any process listening on a port, such as `npm run dev`), with the address that opens in the browser on click and a button that stops the server and its child processes; the right-click menu opens other ports, opens in Chrome or Safari and copies the address or the command. Codex servers are shown in the chats of their folder.
- File menus: HTML files get "Open in Google Chrome" and "Open in Safari" (for the browsers installed) in the chat files panel, project files, turn changes, the file preview and file links in the chat.
- Settings proposals: an agent in a sandboxed Claude chat can propose project settings changes (access sets, folders outside the project, commands outside the sandbox, the sandbox switch); the app opens a review with every change and applies it only when you press Apply.
- Command sandbox: `git worktree` is trusted in the GitHub set, so removing and pruning worktrees no longer asks.
- Command sandbox: trusted commands followed by `2>&1`, `| tail`, `| grep` with one pattern, output to /dev/null or a temporary folder, `cd` and `echo` no longer ask; in sandboxed chats the file tools read and write temporary folders without a prompt; read-only folders outside the project no longer block writes to writable folders inside them.
- Model defaults per project: Project settings → Model sets the model and reasoning a project's new chats start with; the model chip has "Make default in project" and "Make default in all projects". A model or reasoning picked in a new chat now applies to that chat only and no longer becomes the default of every project.
- Chats by ID: "Copy chat ID" now copies `switchboard-chat:<ID>`. When you send such a reference (or a chat's ID or its Claude or Codex session ID) in a Claude chat, that chat gets the `inspect_chat` tool for the chats you named: in one call it shows the chat, its agent session and transcript file, the latest turns, what the app saw (turn starts and ends, errors, background waits, stopped processes), refused requests and the latest transcript events. Chats with access to all chats can inspect any chat. `zsh scripts/chat-lookup.sh <ID>` shows the same in Terminal.
- Command sandbox for Claude chats with the Developer role: shell commands see only the project, its folders outside the project and the ticked shared access sets (GitHub, Node.js, Swift and Xcode, Python, browser engines, Vercel, Homebrew, agent CLIs, Downloads, Apple signing); the rest of the home folder is closed to them. A new project starts with the sets its files suggest. Commands from the sets and the project's own list (such as `gh`, `swift build`) run outside the sandbox without a prompt; any other command that leaves it asks you each time, and "allow for this turn" does not cover it. Read-only system queries (`ps`, `sysctl -n`) always run outside it. Project settings → Command sandbox.
- Project files panel: drawn in the app's colors (row selection and hover, search field like the chat files panel); folders open and close with a sliding animation and a turning arrow, and the arrow keys work as in Finder (Right opens a folder, Left closes it or goes to its parent).
- iPhone app: drop an image (such as the screenshot thumbnail) anywhere on the chat, or paste one from the clipboard with the Paste button that appears above it; Copy and Share show only under the end of the agent's reply, not under each progress note.
- Chat: image paths you paste into a message (screenshots, files from other apps) show as numbered chips with a small preview, in the sent message and in the message field; in the message field they are written as `[path]`, so they work right next to text, and you can drag them to another place in the text and open back into the path by deleting a bracket, with the images shown above the field (click to view, × to remove; removing a chip removes the image). Images open in a viewer over the window (zoom, arrows through the images, Esc to close). Pasting a screenshot from the clipboard saves it and inserts its path; Copy Image on a chip pastes back into the message field as the same file and into other apps as the picture.
- Chat job (Job button in the chat toolbar): set a "done when" criterion for the chat; the panel shows how long the job has been open, what the agent is doing now and the criterion, with Done and Cancel job (cancel also stops the running turn). The agent receives the criterion, and later that the job was closed, with your next message; the transcript does not show these notes.
- Web client looks like the Mac app: sidebar with the Mac, projects and chats, transcript with Markdown, code blocks with Copy and framed tables, approval and question cards, queue and a round send/stop button in the composer, light and dark themes.
- Web client (`Web/`, for Windows and any browser): sign in with the mobile access account, start chats on the Mac's agents and models, follow them with the full message text (up to 100,000 characters per message, the latest 500 messages), stop, queue, answer approvals and questions, and find earlier chats in the archive with the search agent and bring one back to the web. Only chats started from the web or brought back are shown; they leave the cloud 15 days after their last activity and stay on the Mac. Needs the cloud migrations `202611060001_remote_web.sql` and `202611060002_remote_web_cleanup_cron.sql` and an updated Mac.
- iPhone app: answer agent questions and forms from a card above the message field (options, your own answer, Decline; requests with secrets or links stay on the Mac), queue a message or interrupt and send while a chat works (its queue is shown), and choose the role and add-ons within the project default; the role chip shows the add-on icons. Needs the cloud migration `202611050001_remote_interactions.sql` and an updated Mac.
- Background tasks in Claude chats: the panel above the message field (beside sub-agents) lists the commands, dev servers, watchers and workflows the agent or its sub-agents left running in the background, with the command line, run time, the end of the output (refreshed every 2 s while it runs, colors removed) and a Stop button for each one; the agent keeps working. A sub-agent that waits for its own background commands shows as "Waiting for background tasks" and no longer disappears from the list when you send a new message.
- Your own skills in chats: Claude chats load `~/.claude/skills` and the app profile's skills, Codex chats `~/.codex/skills` (read-only, nothing is copied). The agent picks a skill by its description, a used skill shows as a "Skill: name" row in the chat, and typing `/` in the message field lists the engine's skills to insert (`/name` for Claude, `$name` for Codex). Claude Code's own bundled skills stay off.
- Role add-ons "Mail and connectors" and "My Chrome" (shown as envelope and globe icons on the lock chip): the lock chip and the project settings add Gmail and other connectors (reads silent, sends asked) or the user's Chrome to a chat's role, so a Developer chat no longer has to switch to Operator for them; scheduled jobs never get them.
- Binary files in a turn's changes card and in the chat files panel (PDF, images) open in the preview beside the chat instead of an empty diff; PDF documents are shown with PDFKit as scrollable pages fitted to the pane's width.
- Protocol drift diagnostics: events, item types and fields from Codex or Claude Code that the adapter does not recognize are counted by name (never content) instead of disappearing silently; Settings → Accounts shows a one-line summary per agent and the first occurrence of each is written to the system log (category compatibility).
- Nightly agent CLI check: after the nightly tests, on AC power only, Switchboard compares the installed Codex and Claude Code with the verified versions and the latest published ones (npm, at most once a day), runs the no-inference live tests only for a newly installed unverified version, writes compat-status beside latest-status and notifies once per new problem or version.
- Code editor integration, as in T3 Code: files from answers, the preview, the new file tree and turn changes open in your editor at the right line (VS Code, Cursor, Zed, Windsurf, VSCodium, Xcode, Sublime Text and JetBrains IDEs are detected; choose one in Settings → General → Code editor), ⌘-click on a file in a chat opens it there, and the project menu offers "Open in VS Code" for the whole folder.
- Comments on turn changes: in the turn changes window, click a line number (Shift-click for a range), write what should change and "Add to message" puts the file, lines, the quoted diff and your comment into the chat's message for the agent; nothing is sent until you send it.
- Project file tree: the folder button in the chat toolbar (⇧⌘E) shows the chat folder's files in the side panel (git's view without ignored files, or a walk that skips hidden and build folders), with search, preview on click, "Add to message", "Open in" and drag into the composer.
- Codex web searches, image views and dynamic tool calls now appear among a chat's actions instead of being dropped.
- Structured actions: in an open actions card, Codex and Claude file reads, edits, searches, web fetches, sub-agents and MCP tools show a kind icon, a short title, a status badge (running, awaiting approval, denied, failed, done) and their files as links that open like other file links; an edit opens to its inline diff. Chats saved earlier keep their old rows.
- Agent plans: the plan Codex updates and the Claude to-do list (TodoWrite) appear in the conversation as a compact checklist with progress, updated in place as the turn goes on.
- Gemini CLI support via ACP, shown when the CLI is installed (app-owned install, Homebrew or PATH; otherwise Settings → Accounts says "Gemini CLI not installed" and nothing starts): sign in with Google from Settings → Accounts (the CLI runs the browser sign-in in a separate Switchboard profile, your ~/.gemini is unchanged), new chats on Gemini with its own default model from the session's model list, structured tool calls and plans in the transcript, and saved Gemini chats reopen and continue.
- ACP agent catalog: Settings → Accounts → Install Gemini CLI installs it into Switchboard's own folder from the ACP agent registry (npm with scripts disabled, never global; the registry version only when it is on the verified branch, otherwise the verified one) and reconnects; once installed it shows the version with Update to X (checked at most once a day when Settings opens) and Remove. A new ACP agent catalog section lists the registry's agents with a Refresh button and an Installed badge; installing other agents is coming later.
- Silent sub-agent check: every 3 minutes while sub-agents run, Switchboard looks for running ones that have reported nothing for 5 minutes (or their tool call's own time limit plus 3 minutes); they are marked "No response since …" in the sub-agent panel, and once the main agent is idle it gets one message per stall naming them, so it can check, stop and redo the work. Nothing is stopped or retried automatically.
- Chat files: a small tile at the chat's top right sums up its files ("2 changed +494 −4 · 3 mentioned") and grows into a floating panel, hidden again with its arrow; the panel lists, in collapsible sections with smooth animations, the files the chat's turns changed with +/− and every file it mentioned, read or edited. Changed files open a chat changes window with each file's diff turn by turn, mentioned files open in the preview and a button jumps to the message; Escape closes the chat and turn changes windows. A finished answer now ends with a card of its turn's changed files (created files with their type and size) instead of the "± N files" pill; a click opens the turn's changes at that file.

### Changed

- iPhone app redesign: chats that need you and running chats are grouped above the projects with one Mac connection line, the pending approval and the agent's activity stay pinned above the message field, an unconfirmed send blocks only its own chat with clear next steps and is never resent automatically, and the language switch applies without a restart.
- Switching back to a recently viewed chat is instant: recent chats keep their rendered text (up to about 2 million characters in total).
- Agents in every project get a heavy-work rule with the app's instructions: each step that builds, tests, installs or runs a probe counts as heavy, at most 2 heavy steps run at a time on the Mac (checked against the load average), edits are compiled once per hypothesis instead of after every change, and orchestrators keep at most 2 heavy sub-agents running.
- The window stays responsive while chats stream: status lines, context usage and sub-agent updates no longer redraw the sidebar and the chat.
- A streaming answer shows its list of web sources once it finishes (or when a tool call follows it).
- Long chats take less memory, and a closed chat's text is released right away.
- Long chats open instantly: the last screens are shown first and older messages are added above while you read; find, Select All and jumps to old messages load the whole history at once.
- Streaming answers in long chats use less CPU: only the running request is regrouped on each update.
- Long code blocks and previewed source files scroll with less CPU.
- Searching the sidebar no longer stalls in large workspaces: results follow a short pause in typing, show at most 50 chats with Show all (N), and sidebar rows build their menus only when opened.
- Filtering large project file trees, the archive and the command palette no longer lags while typing.
- The chat search index takes less disk space and updates only new messages after a turn; it is rebuilt once after this update.
- Archive search answers short queries immediately (one or two characters list the newest matches first) and never shows results of an older query.
- Diff windows scroll smoothly; copy a diff line or its hunk from the line's context menu (Copy Line, Copy Hunk). Text can no longer be drag-selected inside a single diff line.
- Lower memory use with long chats, Claude and Gemini history, long Codex command output and large inline images (the image cache is capped and large images are decoded at display size).
- When macOS runs low on memory, Switchboard frees cached chat history (except the open chat) and decoded transcript images.
- Chat files can be hidden completely: right-click the tile or the panel and choose "Don't Show Chat Files"; View → Show Chat Files brings them back in every chat. The panel now grows out of the tile's corner and shrinks back into it, and the tile's hover fades in one colour without a darker step.
- Agent answer format: the shared instructions now also ask agents to explain directly with examples from the task, without everyday analogies or metaphors.
- Agent CLI version policy: besides the exact verified builds, Codex and Claude Code versions on the same major.minor branch (for example Codex 0.160.x, Claude Code 2.1.x) now connect as unverified, with a warning beside the agent name in the sidebar and in Settings → Accounts and drift diagnostics shown there; other versions are still rejected.

### Fixed

- Prefer Switchboard’s own verified Codex CLI when installed, so ChatGPT updates do not interrupt sign-in or model selection.
- Command sandbox: a trusted command that writes its log to a temporary file, shows its end with `tail`/`head` and exits with the command's status (`> "$TMPDIR/build.log" 2>&1; code=$?; tail -15 "$TMPDIR/build.log"; exit $code`) no longer asks
- Chat: a quick double click on the Project files button no longer leaves an empty column where the side panel was.
- Claude chats: when a background command ended before the agent's turn did, the agent's next turn on its result no longer runs unseen: its reply reaches the chat, its requests ask you instead of being refused as unattended, and the Claude process stays open for the following notifications.
- iPhone app: changing a chat's role from the phone is no longer rejected by the cloud database.
- Remote access: the connection to the server no longer stays down for good after a network drop during reconnect, so the iPhone sees the Mac again without turning remote access off and on.
- Claude chats: screenshots and PDFs in temporary folders and the user's own attachments are read without a prompt in every role, and a background sub-agent still working after the turn ended gets the role's normal answer instead of a silent refusal of every tool.
- Switchboard no longer quits with a crash when a chat's text changes while the pointer is over the transcript: the hover lookup no longer runs mid-edit, when the message list and its text ranges briefly disagree.
- Scrolling to the end of a chat while another chat is working no longer snaps the bounce back to the edge for one frame.
- Claude chats: a message sent after Stop no longer looks unanswered when the restarted Claude Code first reports a stopped background task; the reply now shows in the chat.
- The chat and the message field also always use the thin overlay scroll bar: the light track with a divider line beside the conversation is gone.
- Scrolling in a chat stays smooth at the edges: the text no longer jumps back for a frame during the bounce past the end, and the copy button of the message under the pointer no longer disappears while scrolling.
- Claude chats whose role allows sub-agents can send follow-up instructions to their own running or finished sub-agents (SendMessage); messages to other Claude sessions stay blocked.
- Scrolling fast to the end of a long chat no longer overshoots into blank space below the last message and snaps back.
- Scrolling right after opening a long chat no longer stutters while older messages fill in.
- Long chats and previewed documents no longer keep a CPU core busy after scrolling (automatic spelling, grammar and substitution checks are off in read-only transcript text).
- After an agent restart, browser_close with the earlier session's token quits the chat's Chrome again: it waits until Chrome actually removes the closed tab before the idle check (which used to keep Chrome open because of that same tab), and a repeated close of an already closed tab no longer fails with session_not_owned but lets an idle Chrome quit.
- Long-running answers write far less to disk: a chat that keeps recording rewrites its stored transcript at most every 10 seconds, and at once when the answer finishes, on chat switch, archive, deactivation, sleep and quit.
- Long-running Claude answers write far less to disk: the chat's session record is saved at most every 10 seconds while the answer streams instead of every second, and at once when the turn starts, finishes or the app quits.
- The sidebar's project list always uses the thin overlay scroll bar: with "Show scroll bars: Always" or a mouse connected it no longer draws a light track that takes a column of the sidebar's width.
- The PR badge in the composer (#123) no longer opens an empty popover with only its arrow and border: when the details cannot be measured beforehand, the popover sizes itself to them.
- The changed-files card under an answer keeps a gap above the next message; the next user bubble no longer touches it.
- A Claude chat whose sub-agents or other background tasks are still running no longer stops them when the next message uses a different model, reasoning level or advisor: the change is applied to the running Claude Code process; if Claude Code refuses it, the reply keeps the previous settings with a note and the new ones apply once the tasks are done.
- A Claude chat's queued messages can be resumed or sent now while Codex is disconnected; the queue buttons follow the chat's own agent.

## [1.1.0] - 2026-11-01

### Added

- Detailed activity: Claude thinking and Codex reasoning appear as a collapsed "Thinking · 12 s" row that expands to the text; shell commands show the command line, a check or "exit 1" badge and, when expanded, the last 200 lines of output with a copy button.
- Continue after limit reset: when a Codex or Claude turn stops on an exhausted usage limit, the chat shows the reset time and a "Continue after reset" button; once clicked, one "Continue where you left off." message is sent a minute after the reset (also after an app restart), unless you write yourself, the chat is busy or archived.
- Command palette on Cmd+K (Go menu): find chats across projects with their status, projects, pages and actions such as New chat, Needs you, Schedule, Archive, Usage and Settings, plus matches in message text; Cmd+1…9 open the nine most recent chats (shown as ⌘1…⌘9 in the palette), Cmd+Shift+[ and Cmd+Shift+] the previous and next chat in sidebar order including collapsed projects, in any keyboard layout, and Cmd+F searches the open conversation.
- Git branch at a glance: project rows and the composer show the current branch, a dot for uncommitted changes and ↑/↓ against the upstream; a chat whose last turn ran on another branch shows that branch in its row and offers "Switch back to X" above the composer.
- Git actions from the composer's branch chip: a "Git" popover with the branch state and Commit, Commit & push, Commit, push & create PR, Push, Pull (fast-forward only) and Create PR (with GitHub CLI); the commit sheet lets you exclude files and pre-fills a model-drafted message in the repository's style, the PR sheet drafts title and body (using the repository's PR template), picks the base branch and can mark a draft; pushing to the default branch asks for confirmation, actions wait while an agent works in the folder, and nothing is forced, rebased or retried.
- Pull request status: the composer and project rows show the branch's GitHub PR as «#123» coloured by state with a ✓/✗/• checks mark (read with your own `gh` sign-in); its popover offers "Open on GitHub" and a per-chat "Watch PR" that checks the open PR every 3 minutes and puts failing or passing checks, new reviews and comments, merge conflicts and merge/close into Needs you with a macOS notification, where "Send to agent" queues one message with the failing checks and a CI log excerpt (or the new comments), only when you click.
- Turn changes for projects in git repositories: each Codex or Claude turn is checkpointed at its start and end under hidden refs in the project's repository (index, HEAD and branches untouched), the answer shows "3 files changed · +12 −4", and a click opens a diff viewer with "Restore files to before this turn".
- Chats in their own git worktree: a new chat in a git project can work "In a new worktree" (created in ~/.switchboard/worktrees on a switchboard/… branch from the project's current branch when the first message is sent, renamed once after the chat's title) or in an existing worktree; the chat's agent, checkpoints, file links and branch chip use that folder, its sidebar row shows the worktree branch, its menu offers Show worktree in Finder and Copy path, and archiving or deleting it asks whether to remove the worktree (never with changes, never the branch).
- Edit and reorder queued messages: the pencil or a double-click edits a waiting message in place (Return saves, Shift+Return adds a line, Esc cancels), and Move up/Move down in its menu, VoiceOver actions or dragging a row change the sending order; a message already being sent cannot be changed, and an edit that arrives after its message went out is refused with a notice and its text goes into an empty composer.

### Changed

- The context ring beside the send button shows the percentage inside it.
- "Context and tokens" popover is easier to scan: the context share with a progress bar, aligned token counts grouped by thousands with spaces, the cached share in percent, the cache as "42 of 60 min", one update time and a shorter note.
- New light "sage" look: green-tinted surfaces instead of pure gray, a moss accent for actions and unread chats, amber for anything that needs you and clay for errors; fewer borders, a raised composer, tool calls as cards, softer code blocks, tables, quotes and callouts.
- Simpler sidebar: no New chat button at the top (use the pencil on a project or Cmd+N); one "Needs you" row gathers waiting chats, important items and notifications; Schedule, Archive, Usage and Settings sit in a bottom dock; chat and project menus are shorter and the same everywhere.
- Composer: one chip for agent, model and reasoning; a context ring with an amber dot when the Claude cache is expired replaces the context and cache text; following the answer is automatic; the role picked for a new chat no longer changes the project default.
- Project settings (formerly Permissions…): roles as cards, browser and sign-in, phone visibility and MCP servers in one sheet.
- Settings has five tabs: General, Notifications, Accounts, Browser and Advanced; browser changes apply by themselves once chats are idle.
- A context compaction shows as a full-width divider where it happened, "Context compacted: 120k → 30k · automatic" (or "· was 120k" when the size after is unknown), with the exact token counts in its tooltip, instead of a small badge; Claude Code compactions now appear too, and the sizes stay after reopening the chat.

### Fixed

- The Git and pull request popovers in the composer open at their full size on the side with more room and scroll instead of running past the screen edge.
- The Git chip opens a native menu at once instead of a popover: the branch with its sync state and changes as a header, then only the actions that apply; Push and Pull close the menu and run with a spinner in the chip, failures show git's output in an alert.

## [1.0.0] - 2026-10-31

First numbered release. Switchboard has been its author's daily client for Codex and Claude Code since September 2026; this version records the state after 263 commits. Earlier changes are in the git log only.

### Added

- Projects and chats: per-project chat lists, drafts, queued follow-ups, unread replies, quotes, file preview with drop and links, chat references and IDs, interface zoom, Russian and English interface.
- Agents: Codex App Server and the Claude Code CLI in app-owned homes, with agent, model, effort and Claude advisor chosen per chat; live sub-agents and background tasks; approval requests; account limits and context usage where the engines report them.
- Archive: agent-written summaries, local full-text search and "Find with agent"; tool outputs are capped while a chat is active and reduced to headline and metadata once it is archived.
- Scheduled jobs owned by the app for both engines, run chats and run history, schedule control and imports from chats.
- Agent browser: a Chrome for Testing per chat with page trees, cards, screenshots, uploads, and session import from the user's Chrome (cookies, Local Storage, IndexedDB).
- Mobile companion for iPhone through the user's own Supabase project, with infrequent publishing while the phone is not in use.
- Integrations: Fringe link, the app's own notch island, Telegram bridge, keep-awake, main window on the built-in display, agent-requested restart that waits for idle chats.
- Plugins and skills: the experimental Headroom provider plugin, the chat directory runtime, and the archive-summary, chat-search, history-patterns, routine-optimizer and schedule-control skills.

### Changed

- Repository layout for the release: design documents moved to `design/`, performance probes to `scripts/perf/`; the September browser research scripts and the workflow prototype were removed; the skill checks run with the test suite.

[Unreleased]: https://github.com/DPostnik/Switchboard/compare/v1.2.0...HEAD
[1.2.0]: https://github.com/DPostnik/Switchboard/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/DPostnik/Switchboard/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/DPostnik/Switchboard/releases/tag/v1.0.0
