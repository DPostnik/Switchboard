# Permission model

The core reference for roles, project access settings, the command sandbox, the external boundary
and approvals. Read this file and the relevant topic guide from section 5 before any change in
these areas, including a one-line fix. If a change makes a statement false, update the doc in the
same commit.

State described: 2027-01-02. Sections 1–4 are the model; section 5 routes to topic guides
(`guides/permissions/*.md`). Historical rollout logs live in
[`guides/archive/permissions-history.md`](guides/archive/permissions-history.md); local design
notes live in `docs/improvements.md`. Where any older document disagrees with this file, this file
wins.

## 1. The model

**The user decides the boundary once. Inside it the agent never waits. Outside it the agent is
refused with a reason it can read. The agent never receives a wider boundary because a command
failed.**

- Boundary of a chat = role + project settings (folders, access sets, trusted commands, named
  Keychain items, command sandbox switch) + app-level shared roots + chat add-ons.
- Only the user changes settings. An agent may write a settings proposal
  (`$SWITCHBOARD_SETTINGS_PROPOSALS`, `SettingsProposals.swift`) for any non-secret app or project
  setting; the app computes its risk and applies it only on user click.
- Target: zero prompts for ordinary work; prompts stay only where the role requires (section 4).

### The four channels

Every operation goes through one of these channels. A fix chooses a channel; it never invents a
fifth.

| # | Channel | For what | Authority | Example |
| --- | --- | --- | --- | --- |
| 1 | Inside the boundary | Ordinary work: granted roots, shell, builds, tests, project `.mcp.json` | OS sandbox compiled from role + project settings | `zsh scripts/test.sh`, `swift build`, edits |
| 2 | Mediated command | Commands needing Keychain, credentials, or own network policy | `nono` broker per command (access set + argument allow-list) | `codesign`, `security find-identity`, `gh`, `git push` |
| 3 | App-owned tool | App/host state: browser, chats, user Chrome, mail, diagnostics, log, restart | Switchboard outside boundary behind MCP relay; per-chat scope | `browser_*`, `inspect_chat`, `project_diagnostics` |
| 4 | Settings proposal | Grants the user has not approved yet; any other non-secret app or project setting | The user | `addFolders`, `addPresets`, `addKeychainItems`, `chatRole`, `autonomyMode`, `codingWorker`, `semanticMemory` |

- Channel 1 is default; agent-editable code/scripts always run in channel 1. Channel 2 is never a
  shell/interpreter; Keychain-capable commands (`security`) enforce an argument allow-list
  (`invocation_policy`, default deny). Channel 3 tools have fixed operations and typed arguments (no
  arbitrary paths/commands). Channel 4 is the only way a boundary widens.

### After a refusal

Decided 2026-11-12: a refusal must cost one step, not workarounds.

1. Classify the exact error first: command-policy denial, missing resource, or nested-sandbox
   startup incompatibility. Bare `Operation not permitted` alone does not prove a missing grant.
2. Use the standard channel 3 tool when available; else send one channel 4 request only for an
   identified missing grant that fixes the failure, and report other blockers without speculative
   grants. Never search for another command, interpreter, path, or flag with the denied effect.
   Denied `rm -rf` uses an explicit approved route or reports the blocker (never an alternate
   interpreter). Narrow SwiftPM exception (invariant 8): with confirmed
   `SWITCHBOARD_EXTERNAL_SANDBOX=1`, use `swift build/test --disable-sandbox` (or project wrapper)
   only before build/test/plugin execution starts (`sandbox-exec: sandbox_apply: Operation not
   permitted`); `nono` stays active. PostgreSQL `shmget` needs a separately available isolated test
   DB; otherwise report the blocker.
3. Continue independent work while the request waits; name open requests in the final message.
4. The user answers once in the requesting chat; the grant persists per project and resumes the chat.
5. Safe recurring cross-project requests become defaults via grant review (section 7).

## 2. Terms

| Term | Meaning | Code |
| --- | --- | --- |
| Role | Named profile: Reader, Editor, Developer, Routine operator, Operator | `AgentRole`, `AgentRoleCatalog` (`AgentRoles.swift`) |
| Profile | Resolved rights of one chat | `AgentPermissionProfile` (`AgentPermissions.swift`) |
| Project folders | Extra roots declared by a project (read-only or writable) | `AgentPermissionProfile.Root` |
| Shared roots | App-level folders for all projects (opt-in, empty by default) | `SavedState.sharedRoots`, `SharedRootsSettings.swift` |
| Access set | Named bundle of shell paths and trusted commands | `AccessPreset` (`AccessPresets.swift`) |
| Command sandbox | Per-project switch + shell grants compiled from folders and sets | `CommandSandbox`, `Project.commandSandbox` |
| Trusted command | Literal command prefix from an access set or project settings | `CommandSandbox.unsandboxed`, `AgentCommandPolicy` |
| External boundary | `nono` OS sandbox around the provider process tree | `ExternalSandbox.swift`, `NonoRuntime/` |
| Mediated command | Command the `nono` broker runs with its own grants | `ExternalSandboxCommand` |
| Relay | Socket connecting sandboxed provider to external app-owned MCP | `SandboxRuntime/mcp_host.py`, `mcp_relay.py` |
| CLI sandbox | Claude Code's own Seatbelt Bash sandbox (fallback when ineligible) | `ClaudeLaunchPolicy.sandboxSettings` |
| Add-on | Extra chat right: Mail and connectors, My Chrome, SSH access (chat-only) | `RoleAddOn` |
| Ledger | Audit record of every asked, allowed and denied decision + `reason` | `CapabilityLedger.swift`, `AgentCapabilityRecord` |

`scripts/check-agent-boundary.py` checks `AgentContract` module boundaries (unrelated to `nono`).

## 3. Invariants

A change that breaks one of these is wrong, whatever it fixes.

Authority
1. `AgentPermissionProfile` and the role catalog are the only authority. Enforcement code compiles
   them; it never adds rights of its own. A model cannot create a grant.
2. Roots, cookie sites and approved MCP servers come from the project and the app settings, never
   from the agent, the command text or the current directory. Generated policy uses absolute,
   canonical roots. No `--allow-cwd`.
3. Shared roots and project folders reach only roles with `acceptsExtraRoots` (Developer, operators).
   Editor and Reader never get them. `~` and the app data folder are refused as roots.
4. Policy files, the relay server list and nono state live outside every agent-writable root
   (`~/Library/Application Support/Switchboard-sandbox/workers/<id>/`). A grant that contains this
   state is dropped, never widened.

Enforcement
5. Never answer an approval request automatically from a text heuristic, an observation or a prompt
   string. The app answers only from the profile (roots, tool set, role lists) or from a field the
   provider itself sets (for Claude Bash: `dangerouslyDisableSandbox`). One opt-in exception (user
   decision 2026-12-25): with autonomy on and access mode Live, the app may send `allowOnce`, never a
   denial or a wider grant, for a request that `CoordinatorApprovalClassifier` finds yellow (plain
   cleanup of temporary or build folders under `nono`) both before and after an isolated check.
6. Never widen file-tool roots to make a shell command pass. Access-set paths are for commands.
7. Never write shared or global provider rules (`~/.codex`, `~/.claude`, project `.codex/rules`) to
   grant a chat something. They leak to other chats, roles and the user's own CLIs.
8. A nested-sandbox failure is fixed by turning the inner sandbox off (`--disable-sandbox`,
   `-Xfrontend -disable-sandbox`, the CLI's `sandbox` setting) while the external boundary stays.
   Only with confirmed external enforcement; see the narrow SwiftPM startup rule above.
   Never by removing the outer one or granting the home folder.
9. The external boundary is used only when it is eligible (`ExternalSandboxPlanner.eligibility`).
   Otherwise the chat falls back to the provider's native path with prompts. The fallback is logged
   and visible; it is never an unrestricted run.
10. A settings or role change replaces the affected provider process. Revocation stops the old
    process group and its descendants before the new rights are claimed. Other chats keep their
    approvals.

Secrets
11. Credentials are never copied between homes and never reach an agent-readable place: not
    arguments, environment, files inside the grants, logs or the ledger. The session has no
    Keychain; only a mediated command or the app reads it. One deliberate exception (user decision
    2026-11-12): a named Keychain item the user granted to a project (`Project.keychainItems`) is
    readable by that project's agents through the mediated `security find-generic-password` forms.
    Per item, visible and removable in the project settings, listed by the grant review; never the
    whole Keychain and never a reserved item (`KeychainItemRule.reserved`).
12. Secret paths (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.config/gh`, project env files `.env` and
    `.env.<suffix>` at any depth of every granted folder, provider credential files) stay denied
    inside every restricted role. The env file templates `.env.example`, `.env.sample`,
    `.env.template` hold no secrets and stay open (`ProjectSecretFiles`, 2026-11-21; under the
    boundary for the whole process tree, see section 5). Development env files exception (user
    decision 2026-11-30): the Developer session may read, never write, `.env`, `.env.local`,
    `.env.development*` and `.env.test*` in its own project folder unless the project turns it off.
    One deliberate exception (user decision 2026-11-13): mediated gh's own sandbox reads
    `~/.config/gh` (read-only), only while its `hosts.yml` holds no plain-text `oauth_token` (the
    token stays in the Keychain). The session and every other command never get it. Second exception
    (user decision 2026-11-20): the `docker` access set opens the Docker daemon socket file inside
    `~/.docker` (`--allow-unix-socket` plus `--bypass-protection` on that one file); the folder and
    `config.json` stay denied. Third exception (user decision 2026-12-31): mediated `ssh`'s
    per-target intercept route reads (read-only) only the single user-granted key file inside
    `~/.ssh` (via `fs_read_file`; `known_hosts` is extracted per target into the worker folder),
    while `~/.ssh`, other keys and the main session stay closed.

Process
13. Never retry a turn, an answer or an action after an uncertain transport result.
14. Both providers are checked for every change. A rule added for Claude is added for Codex in the
    same change, or the gap is written into section 5.
15. Every `asked`, `allowed` and `denied` answer records a `reason`. A new reason value updates
    `.agents/skills/access-review` in the same commit.
16. App-owned copy (denial texts, notices, settings) ships in Russian and English.

## 4. Decisions already taken

Do not reopen these without the user. Full specifications live in the topic guides (section 5).

| ID | Role | Files | Shell | Network | Prompts |
| --- | --- | --- | --- | --- | --- |
| `reader` | Reader | `readOnly` (writes in `research/`) | `off` | `on` | never |
| `editor` | Editor | `project` (no extra roots) | `sandboxed` (off for Claude) | `off` | only writes outside project |
| `developer` | Developer | `project` (+ folders + shared roots) | `on` | `on` | only ask list (`roleAsk`) |
| `routine-operator` | Routine operator | `project` (+ folders + shared roots) | `on` | `on` | blocked: never waits |
| `operator` | Operator | `unrestricted` | `on` | `on` | never; no boundary |

- **External boundary (`nono`):** pinned, bundled, vendor signature verified before each use; session
  union for paths, mediation only for Keychain/network-identity commands; ineligible projects fall
  back visibly. Details: [`guides/permissions/nono-mediation.md`](guides/permissions/nono-mediation.md).
- **Role command lists & `$TMPDIR` (2026-12-25):** Developer asks on `rm -r`, `git reset --hard`,
  `git clean` (under `nono` too: card per command, `roleAsk`, no turn-grant; unattended refuses
  without settings hint) and denies `sudo`, `launchctl`, `defaults write`, `diskutil`, `security`,
  `git push --force`, `osascript`. Safe `rm` (temporary paths and variables, [conditions](guides/permissions/providers-and-gaps.md))
  is not asked. Routine operator runs as written under `nono` with `denyRootRemoval`.
- **Scheduled runs (2026-12-25):** no cross-chat read tools, no add-ons, no `request_app_restart`
  (`--no-restart`); only `project_diagnostics` (and `app_log` in Switchboard's own project).
  `Routine operator` has connectors and mail off; a job's `allowRemoteConnectors` opt-in (job editor
  or Operator schedule tools) widens `off` to `read` on every provider, only for a role with network.
- **Secrets, `.env*`, Docker, Keychain:** shared roots opt-in; named Keychain items via mediated
  `security`; Docker via `docker` set socket only; `.env*` closed globally except templates and
  Developer read-only project dev `.env*`; HF tokens in `protectedHomePaths`; SQLite backup keys (`Switchboard.SQLiteBackup`) stay host-only in reserved Keychain, never exposed to agents or Web; the Google Drive sign-in of the backups stays in the app-owned `<dataRoot>/rclone.conf` (`0600`), used only by the host-run `rclone` outside `nono`, never `~/.config/rclone/rclone.conf`; the same holds for the Direct Tailscale keys (`Switchboard.DirectRemote.v1`, `Switchboard.Bridge.v1`), and that server runs in the host app outside `nono`.
- **Overview coordinator (2026-12-26):** a strict `Reader` on Claude, Codex and Antigravity, whatever
  role the project has: no shell, file writes (`research/` included), connectors, extra roots, Keychain
  items, proxy credentials or `RoleAddOn` (`Chat.resolvedRole`, `Chat.permissions(in:)`). Keeps
  chat, backlog (writes too), app-state (with `get_account_limits`) and handoff tools + coordinator-only
  `list_chats.include_coordinator_state`, `archive_chat`/`unarchive_chat` and chat control (send, stop, continue, model, list of pending
  requests). A mutating call needs the per-launch token and a turn the user started; app-started turns
  are refused, and a send at the user's request needs no second confirmation for any active chat.
  With autonomy on (default off), the app writes quiet digests (no tools), once stops and continues a
  silent turn, triages failed coordinator/plan chats (`CoordinatorWakeupTriage`), and after 5-min idle
  answers reversible text questions via tool-less `CoordinatorTakeoverTriage` (strict-`Reader` audit;
  never on pending actions/proposals/browser assist, fresh drafts, opted-out chats, `Operator` or outside `nono`).
  Opt-in assistant (user decision 2027-01-01, per-project `SavedState.assistantEnabledProjects`, enabling Direct + confirm): the ephemeral read-only `assistantInvestigatorV1` (`--assistant-investigator`, inside `nono`, `network: false`, single-project isolated) only proposes; the host's `AssistantActionGate` decides, Shadow before Live, on assistant-owned projects. Other projects keep the wakeup and takeover above.
  Yellow approvals (invariant 5) follow access mode (`off`/`trial`/`live`: `allowOnce` alone);
  `decide_access_request` applies user decisions only in a user turn in `live`, never on red.
  Launching cards and plan steps (2026-12-26) needs a user turn and the launch mandate (on by default since 2026-12-30, only with autonomy, off by default). On the web, more autonomy and the Watchdog are Direct-only with confirmation; less is not. The target keeps its role; `Operator`, the user's Chrome, mail/connectors, no sandbox or no `nono` refuse. A project with secrets runs as `autonomy-no-secrets`; a refused secret stops the plan. `AutonomyLaunchGate` limits every launch without the user's click, auto-advance and `queue_plan`. It answers no other approval and never gets `run_coding_worker`, diagnostics or restart. Accepted risk: Codex only approximates the missing shell. Details: [`channel3-tools.md`](guides/permissions/channel3-tools.md).
- **Autonomous self-healing (2026-12-26):** opt-in (`off`/`shadow`/`live`, needs autonomy). `shadow` diagnoses without tools (on assistant-owned projects opt-in read-only `assistantInvestigatorV1` inside `nono`); `live` (Switchboard only) dispatches repairs from `AutonomySelfHealingEngine` onto `AutonomyBacklogExecutor` as `autonomy-fix-worker` (since 2026-12-29, P0/P1 before backlog work and with its Green/Yellow/Red zones), 3 `nono` stages, independent evaluation, idle restart and 10-min soak before publish (backlog builds: 3-min soak, 8-min cooldown, app-owned in `SavedState`); protected paths or `PendingAction` quarantine (`channel3-tools.md`).
- **Backlog grooming (2026-12-26):** `autonomyBacklogGroomV1` has no tools and writes no file (10/hour, 40/day; `off` projects are never read); only the user makes an item `ready`, except rollout-safe `.groomerReadyLight` (kill switch + `autoReadyLightEnabledAt`, deterministic `light` 1–5 verified non-protected files, 0 questions/secrets, 5/project/day cap, 1-click Cancel in Overview) and, on assistant-owned projects (2027-01-01, ships with the assistant), `.assistantReversible` for eligible raw items with 0 Red files and no architectural trigger (logged, 1-click Redo; Yellow still waits in `branchReady`).
- **Backlog execution (2026-12-27, project mode `branchOnly` or higher):** `AutonomyBacklogExecutor` runs user-confirmed `ready`, eligible `.groomerReadyLight` (real `git diff` re-checked for unsafe files and <=5 files before merge/deploy) and (with the assistant) `.assistantReversible` items, with bounded recovery fixes (<=2 attempts, `recursionDepth` <=1; `protected-paths.json` v1 blocks predicted protected paths and v2 adds Red/Yellow/Green zones via `AutonomyPathZonePolicy`: Red never auto-publishes, Yellow waits in `branchReady`), as `autonomy-backlog-worker`
  (chat role without `github`/`apple-signing`/connectors/add-ons/secrets; closed for Operator, Reader or no sandbox), in a standalone clone (no extra folder that is or holds the clone or the repository); the user merges. `AutonomyLaunchGate`, conflict locks,
  `ChatDirectory` guard (no restart, control or backlog writes); `CoordinatorAccessHandling` never answers its cards, a `PendingAction` quarantines (`channel3-tools.md`).
  Optional `autonomy-backlog-worker-offline` (2027-01-01, ships in steps; per-project `allowOfflineBacklogWorker`, default off): the `fixWorkerProfile` clean set plus an APFS clone of `Web/node_modules`. A network denial ends the run with `needs_network` without pausing the queue; only a Direct, confirmed click starts it with the standard role. After a merge, video guides use the isolated `autonomy-video-guide-worker`.
  `fullCycle` in Switchboard (current watchdog) builds, restarts when idle, soaks 3 min (8-min cooldown; >1 deploy in 30 min pauses) and publishes; Web/text/media publish without restart. Interactive Developer/Operator chats park verified worktree branches via `park_branch` (`--batch-pool`, `--pool-no-restart`); mixed batches run V1 tests (`nono --block-net`) before V2 signed build, conflicts use narrowed `autonomy-batch-integrator` and Web `flushVerificationPool` uses restart confirmation + `poolDigest` CAS. Since 2027-01-01 (user decision) the pool publishes every batch after the soak, protected files too, and never waits for the user's check (`channel3-tools.md`).
  `fullCycle` in another project (2026-12-29; `Project.deliveryBoundary`, 2027-01-02): `own` merges a branch that passed `autonomyVerifyCommand` on this Mac and, with `github`, pushes; `client` stays `branchOnly` (never pushes/merges to `main`/`master`; `client -> own` Direct + confirm).
  `run_autonomy_self_check` (2026-12-29; interactive Developer/Operator in Switchboard only): the app runs fixed scenarios in a temporary data folder; no path or command arguments (`channel3-tools.md`).
- **Extended settings proposals (2027-01-01):** channel 4 covers all non-secret app and project settings. The app alone classifies each effective change as `safe` or `boundary` (one `boundary` item decides); both still need the user's Apply, and host-only secrets are refused (`channel3-tools.md`). On the web a `boundary` proposal is applied only over Direct with a confirmation bound to its digest (`providers-and-gaps.md`).
- **Mediated SSH (2026-12-31):** project `SSHTargetRule` targets (`user`, `host`, `keyName`, optional `port`) activate only via chat-only `RoleAddOn.ssh` toggled in a chat on Mac or Web (same composer add-on toggle as `mail`/`userChrome` when prerequisites hold; never project defaults, handoffs, plans, scheduled or autonomous runs; auto-cleared when prerequisites vanish; audited in `access-review`). `addSSHTargets` proposals can also be approved on Web (without `keyName`, with remote-exec warning). Per-target `nono` intercept routes mediate `/usr/bin/ssh` with `argv_prepend` + `--`, per-target worker `known_hosts`, and single-key `fs_read_file`. Accepted risk: an SSH target is a remote execution and data-egress channel outside `commandInspection` and `allowedDomains` (`nono-mediation.md`).
- **Other standing decisions:** sub-agents inherit parent rights; newer stored rights fail closed on
  downgrade; a plan reviewer reads the project only inside `nono` (no shell or writes, `list_backlog` as the only MCP
  tool, 15 turns or calls), else runs without tools; dangerous Web actions work only over Direct Tailscale with a separate one-time confirmation, never over Supabase (2026-12-30); other surfaces (dictation, Web, plans, backlog, cards): section 5 guides.

## 5. Current state and topic guides

| Topic | Guide |
| --- | --- |
| `nono` boundary, access sets, mediated commands (`codesign`/`security`/`git`/`gh`/`pgrep`/`ssh`), env/HF/Docker/XDG/network/proxy rules, rollback switches, downgrade safety | [`guides/permissions/nono-mediation.md`](guides/permissions/nono-mediation.md) |
| Provider matrix (Codex / Claude / Antigravity), `decideBash` matrix, `roleAsk` soak cutoff, ACP details, remote/dictation/retired decisions, **Known gaps**, **Full Code map** | [`guides/permissions/providers-and-gaps.md`](guides/permissions/providers-and-gaps.md) |
| Channel 3 MCP servers, `ChatDirectory.Flag` gates, scheduled runs, handoffs/plans, cross-review, coding worker, backlog, app-state/schedule-control, coordinator/archive, Overview/cards, mail, user Chrome, parked tabs, running-build check, `AgentAutonomy` | [`guides/permissions/channel3-tools.md`](guides/permissions/channel3-tools.md) |
| Historical rollout diaries & retired-surface logs (2026-11 – 2026-12) | [`guides/archive/permissions-history.md`](guides/archive/permissions-history.md) |

## 6. How to fix a defect in this area

1. **Capture the real failure first** (`inspect_chat` / `scripts/chat-lookup.sh`, ledger `reason`,
   exact error) and classify: prompt (`asked`/`hookAsked`), app refusal (`denied`/`hookDenied`), OS
   sandbox refusal (`Operation not permitted`, no ledger row), or fallback (`externalSandbox` log).
2. **Pick one channel (section 1):** granted work → channel 1; Keychain/credential → channel 2;
   app/host state → channel 3; ungranted → channel 4; deny-listed → keep denied, clarify reason.
3. **Check invariants (§3) and decisions (§4);** ask the user before changing either.
4. **Keep the fix minimal** (no second policy layer) and **verify (§8)**; update section 5 guides.

| Wrong fix | Why it is wrong | Right direction |
| --- | --- | --- |
| Add `ps` to trusted commands | Trusted commands stay inside `nono`; `ps` cannot run there | Channel 3: `project_diagnostics` |
| Run verification queue outside boundary | Runs agent-editable project scripts (sandbox escape) | Move only load/process facts to channel 3 |
| Put a `nono` policy on `/bin/zsh` for caches | Shells are not authority carriers; `nono` denies direct exec | Session union for paths, mediation for Keychain |
| Guess CLI sandboxing from command text (`runsSandboxed`) | False prompts and unsandboxed escapes | Use CLI's `dangerouslyDisableSandbox` flag |
| Auto-answer approvals after "observing" a match | Observation is audit, not authority | Establish the boundary to remove prompts |
| Add project folders to Codex writable roots for cache | File tools gain the same write access | Access-set path in session union |
| Pass Claude token in env var | Agent Bash reads env via `sysctl KERN_PROCARGS2` | Pass via fd 3 through launcher |
| Build tests from adapter's own constants | Pass while real provider protocol differs | Copy sanitized real provider fixtures |

## 7. Grant review

Review project grants about twice a week with `.agents/skills/access-review` (proposes only; user
applies): **Remove** unused/overbroad/forbidden grants, **Narrow** single paths/commands to access
sets or tighter prefixes, **Promote** safe cross-project grants to defaults, and **Report**
`denied_then_retried` loops. Audit every named Keychain item (remove if no script reads it). Write
removals as one-rule settings proposals (`removePresets`/`removeFolders`/`removeCommands`/
`removeKeychainItems`) and log in `docs/access-reviews.md`.

## 8. Verification & code map

- Run `zsh scripts/test.sh --filter PermissionsDocSyncTests` for doc/contract sync, plus the
  relevant permission suites (`AgentRoleTests`, `AgentCommandPolicyTests`, `CommandSandboxTests`,
  `ExternalSandboxTests`, `ClaudeInteractiveTests`, `CodexWorkerIsolationTests`,
  `AgentPermissionSupportTests`, `SettingsProposalTests`, `CapabilityLedgerAuditTests`,
  `RoleAddOnTests`), `python3 -B scripts/test-prepare-nono.py`, and
  `python3 scripts/test-access-review.py` when ledger/presets change. Add negative tests for every
  new allowed shape.
- Live checks for both providers: new + resumed Developer chat runs with zero prompts; outside
  action is refused with expected ledger `reason`; record results and gaps in `docs/improvements.md`.
- Full Code Map: [`guides/permissions/providers-and-gaps.md#code-map`](guides/permissions/providers-and-gaps.md#code-map).
