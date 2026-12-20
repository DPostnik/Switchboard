# Permission model

The single reference for roles, project access settings, the command sandbox, the external boundary
and approvals. Read it before any change in these areas, including a one-line fix. If a change makes
a statement here false, update this file in the same commit.

State described: 2026-11-12. Sections 1-4 are the model and change rarely. Section 5 is the current
implementation state and changes with every delivered step.

Sources this file condenses (local, not in git; read them only for history and evidence):
`docs/handoffs/permission-runtime-2026-11-11/decision.md` and `solutions.md` (nono decision),
`docs/handoffs/claude-boundary-2026-11-12/plan.md` and `handoff.md` (Claude plan v3),
`docs/harness-permissions.md`, `docs/research/permissions-audit-2026-11-11/report.md`,
`docs/improvements.md`. Where one of them disagrees with this file, this file wins; fix the conflict
here or ask the user.

## 1. The model

**The user decides the boundary once. Inside it the agent never waits. Outside it the agent is
refused with a reason it can read. The agent never receives a wider boundary because a command
failed.**

- The boundary of a chat = its role + the project's settings (folders, access sets, trusted
  commands, named Keychain items, command sandbox switch) + the app-level folders for every project
  + the chat's add-ons.
- Only the user changes these settings. An agent may write a settings proposal
  (`$SWITCHBOARD_SETTINGS_PROPOSALS`, the chat's own folder, `SettingsProposals.swift`); the app
  shows it and applies it only on the user's click.
- The target is zero prompts for ordinary work. A prompt is kept only where the role says so
  (section 4). A new prompt is a regression; a silently widened grant is a worse one.

### The four channels

Every operation an agent performs goes through exactly one of these. A fix chooses a channel; it
does not invent a fifth.

| # | Channel | For what | Who holds the authority | Example |
| --- | --- | --- | --- | --- |
| 1 | Inside the boundary | Ordinary work: files in the granted roots, shell, builds, tests, the project's own `.mcp.json` servers | The OS sandbox, compiled from the role and project settings | `zsh scripts/test.sh`, `swift build`, edits |
| 2 | Mediated command | A command that needs something the session must never hold: the Keychain, a credential, its own network policy | The nono broker; the policy is per command and comes from an access set; an argument allow-list where the command could reach more than it needs | `codesign`, `security find-identity`, `gh`, `git push` |
| 3 | App-owned tool | An operation on app or host state: browser, chats, user Chrome, process list, load, unified log, app restart | Switchboard itself, outside the boundary, behind the MCP relay; per-chat scope and consent | `browser_*`, `inspect_chat`, `project_diagnostics` |
| 4 | Settings proposal | Anything the user has not granted yet: another folder, an access set, a trusted command, a named Keychain item | The user | `addFolders`, `addPresets`, `addCommands`, `addKeychainItems` |

Rules for the channels:

- Channel 1 is the default. Code the agent can edit (project scripts, build scripts) always runs in
  channel 1, also after the script changes. Never move a build or a project script outside the
  boundary to make it pass.
- Channel 2 is never a shell or an interpreter. A shell cannot carry extra rights in nono's model.
- A mediated command that can reach the whole Keychain (`security`) carries an argument allow-list
  (nono `invocation_policy`, default deny): only the listed argument forms run, everything else is
  refused by nono.
- Channel 3 tools have a fixed operation and typed arguments. They accept no command line, no
  arbitrary path and no code. The app checks the chat's role and project before it acts. "The agent
  asks Switchboard and Switchboard performs it" means this channel, not a forwarder for failed
  commands.
- Channel 4 is the only way a boundary gets wider.

### After a refusal

Codex 0.167.0 delivery (2026-11-15): the existing developerInstructions override does
not update an established resumed model context. The adapter also sends the same
fixed app-owned guidance through turn/start additionalContext application fragments
(developer authority), gated to this exact checked protocol. UTF-8 chunks preserve
the provider's 1,000-token per-value cap. No user input, permission, grant or retry
policy changes. Cold resume may repeat the current update once; compaction rebuilds
the current configured developer bundle. Runtime instruction mutation without worker
replacement is outside this contract. Live verification remains required.

Decided by the user on 2026-11-12. A refusal must cost one step, not twenty minutes of workarounds.

1. Classify the exact error before choosing a route: command-policy denial, missing resource, or
   known nested-sandbox startup incompatibility. Bare `Operation not permitted` alone does not
   identify a missing folder or access set. Preserve the exact error and the active boundary facts.
2. For a real command or resource denial, use the standard app-owned tool when available. Otherwise
   send one access request (channel 4) only for an identified missing grant that can resolve the
   failure; report other blockers without speculative broad grants. Do not search for another
   command, interpreter, path or flag with the denied effect. Denied deletion (`rm -rf`) uses an
   explicit approved route when available; otherwise report the blocker. Never use an alternate interpreter. Narrow exception (invariant 8):
   with confirmed `SWITCHBOARD_EXTERNAL_SANDBOX=1`, proactively use SwiftPM `swift build
   --disable-sandbox` / `swift test --disable-sandbox`, or the existing project wrapper. This is
   channel 1: only the inner SwiftPM sandbox is disabled; nono and every external grant stay.
   The known `sandbox-exec: sandbox_apply: Operation not permitted` during manifest-evaluation
   startup permits this correction only before build, test or plugin execution starts. No uncertain
   action is replayed. Without confirmed external enforcement, do not disable the sandbox.
   Other EPERM, file, network, command-policy and PostgreSQL `shmget` failures are excluded.
   PostgreSQL needs a separately available, authorized isolated test database; otherwise report
   the blocker, never broader grants, the user's database or removal of the external boundary.
3. The agent continues the independent part of the task while the request waits, and reports the
   request in its final message if it is still open.
4. The user answers once, on the request card in the requesting chat. The grant is a project
   setting, so no later chat asks again. After the answer the app queues one fixed message to that
   chat; its next turn starts the provider process with the new rights and continues the same task
   (built, unit-tested; see section 5).
5. A request that repeats across projects for a safe standard resource becomes a default (an access
   set or a role default), found by the review in section 7. It must not stay a per-project grant.

## 2. Terms

Use one term for one concept, in code comments, copy and reports.

| Term | Meaning | Code |
| --- | --- | --- |
| Role | Named permission profile: Reader, Editor, Developer, Routine operator, Operator | `AgentRole`, `AgentRoleCatalog` (`AgentRoles.swift`) |
| Profile | The resolved rights of one chat | `AgentPermissionProfile` (`AgentContract/AgentPermissions.swift`) |
| Project folders | Extra roots a project declares, read-only or writable | `AgentPermissionProfile.Root` |
| Shared roots | App-level folders for every project, opt-in, empty by default | `SavedState.sharedRoots`, `SharedRootsSettings.swift` |
| Access set | A named bundle of shell paths and trusted commands (github, swift, apple-signing, ...) | `AccessPreset` (`AccessPresets.swift`) |
| Command sandbox | Per-project switch and the shell grants compiled from folders and access sets | `AgentPermissionProfile.CommandSandbox`, `Project.commandSandbox` |
| Trusted command | A literal command prefix from an access set or the project settings | `CommandSandbox.unsandboxed`, `AgentCommandPolicy` |
| External boundary | The nono OS sandbox around the whole provider process tree | `ExternalSandbox.swift`, `NonoRuntime/` |
| Mediated command | A command the nono broker runs with its own grants | `ExternalSandboxCommand` |
| Relay | The socket that connects a sandboxed provider to app-owned MCP servers outside | `SandboxRuntime/mcp_host.py`, `mcp_relay.py` |
| CLI sandbox | Claude Code's own Seatbelt sandbox for Bash (the path Claude uses today) | `ClaudeLaunchPolicy.sandboxSettings` |
| Add-on | An extra right a chat adds to its role: mail and connectors, My Chrome | `RoleAddOn` |
| Ledger | The audit record of every asked, allowed and denied decision, with a `reason` | `CapabilityLedger.swift`, `AgentCapabilityRecord` |

`scripts/check-agent-boundary.py` checks the module boundary of `AgentContract`. It is unrelated to
the external boundary.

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
   provider itself sets (for Claude Bash: `dangerouslyDisableSandbox`).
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
    One deliberate exception (user decision
    2026-11-13): mediated gh's own sandbox reads `~/.config/gh` (read-only), only while its
    `hosts.yml` holds no plain-text `oauth_token` (the token stays in the Keychain). The session and
    every other command never get it. Second exception (user decision 2026-11-20): the `docker` access
    set opens the Docker daemon socket file inside `~/.docker` (`--allow-unix-socket` plus
    `--bypass-protection` on that one file); the folder and `config.json` stay denied.

Process
13. Never retry a turn, an answer or an action after an uncertain transport result.
14. Both providers are checked for every change. A rule added for Claude is added for Codex in the
    same change, or the gap is written into section 5.
15. Every `asked`, `allowed` and `denied` answer records a `reason`. A new reason value updates
    `.agents/skills/access-review` in the same commit.
16. App-owned copy (denial texts, notices, settings) ships in Russian and English.

## 4. Decisions already taken

Do not reopen these without the user.

- nono (pinned, bundled, vendor signature verified before each use) is the external boundary. No
  custom broker, no Docker, no runtime download of the helper.
- Session rights are the union of the project, its folders and its access-set paths. Mediation is
  only for Keychain and network-identity commands (`solutions.md`, option 1).
- Roles, at the level a fix needs:

  | Role | Files | Shell | Network | Prompts |
  | --- | --- | --- | --- | --- |
  | Reader | read-only, writes only in `research/` | off | on | never |
  | Editor | project only, no extra roots | sandboxed (off for Claude) | off | only writes outside the project |
  | Developer | project + folders + shared roots | on | on | only the ask list |
  | Routine operator | project + folders + shared roots | on | on | blocked: a run never waits |
  | Operator | unrestricted | on | on | never; no boundary |

  Routine operator: when the external boundary (`nono`) is active (Claude, Codex and Antigravity; `enforcesAuditRoles`),
  the role runs as written (`running`), never unrestricted, with its own roots, command sandbox and deny list; unattended
  actions outside the boundary or on the ask list are refused. When the boundary is unavailable or rolled back, Claude
  and Codex fall back to audit mode (`wouldDeny`).

- Developer keeps asking for `rm -r`, `git reset --hard`, `git clean`. Developer is denied, with a
  reason and without a prompt: `sudo`, `launchctl`, `defaults write`, `diskutil`, `security`,
  `git push --force`, `osascript`.
- `osascript` under the boundary only as a mediated command enabled in the role (off by default).
  `pkill` and `screencapture` are not trusted and not mediated.
- Shared roots are opt-in. Nothing is granted until the user adds a folder.
- Named Keychain items (2026-11-12): a project may be granted single generic-password items (service,
  optional account). The agent asks with `addKeychainItems` and the reason; the user applies once on the
  request card; later chats of that project are not asked. Enforcement is nono's argument allow-list on
  the mediated `/usr/bin/security` (exact `find-generic-password` forms, default deny), not an app
  helper or an approval backend. The whole Keychain is never granted. Only the project settings fill the
  list (`Project.commandSandbox(extraRoots:)`), so Reader and Editor never get it.
- Mediated git and gh (2026-11-13): the Keychain only for `push`, `fetch`, `ls-remote` in the exact shapes of section 5;
  agents lose their own command aliases, custom credential helpers, `GIT_SSH_COMMAND`, `GIT_CONFIG_*` injection,
  non-https protocols, `git pull` (use fetch and merge) and `gh auth token`/extensions/aliases. The user's global git
  config stays effective (commit identity). Remote-host pinning is a later step.
- For Claude Bash the CLI's own `dangerouslyDisableSandbox` flag is the sandbox decision. No text
  heuristic (the removed `runsSandboxed`) comes back.
- Under the boundary an action outside the roots fails; the command itself is never asked about.
  The agent then follows "After a refusal" in section 1: one access request for a durable project
  setting, no workaround (user decision 2026-11-12; it refines the earlier "fails, not asked").
- Docker (2026-11-20): only through the `docker` access set, which opens the daemon socket file and
  nothing else in `~/.docker`. Never a folder grant of `~/.docker` or a bypass of a whole folder.
- Project env files (2026-11-21): `.env` and `.env.<suffix>` close at the external boundary for both
  providers, for the session and every mediated command, read and write, files created later and
  nested folders included; only the three templates stay open. Agents reach a project secret through
  a named Keychain item (`addKeychainItems`), never through the file. No mediated command regains it.
  Changed for development files only (2026-11-30, next entry).
- Development env files (2026-11-30): Developer reads `.env`, `.env.local`, `.env.development*` and
  `.env.test*` of its own project by default, because an app the agent starts runs inside the same
  boundary. The user accepted that the agent can therefore read these keys and has network access;
  they must be development keys. Read-only, per-project off switch that only the user changes, no
  settings proposal. Other suffixes, other granted folders, other roles and mediated commands stay closed.
- Phone role choice (2026-12-01): from the phone the user may give a chat any role the desktop composer
  offers, Operator included, also above the project's role (`DeskModel.remoteRoles`). This replaces
  audit finding M3 for roles. The phone signs in as the single owner, and the choice has the effect
  it has on the Mac: one chat, from its next message, and an Operator chat runs without the
  boundary. Accepted consequence: the Supabase owner account can start unrestricted work on the Mac.
  Add-ons from the phone stay within the project default; scheduled jobs stay within the project's
  job role. An unknown role id fails closed.
- Phone approval scopes (2026-12-01): the phone card offers the scopes of the desktop card, "Allow for
  this turn" and "Allow in this chat", only when the provider offered them for that request
  (`AgentInteraction.canAllowTurn`, `canAllowChat`) and the phone shows the whole request (up to
  `RemoteApproval.detailsLimit`, 32,000 characters). The reply names its scope in the command text;
  the Mac rebuilds the offer and rejects a scope it did not publish. Still the user's click, never
  an automatic answer (invariant 5); no new grant kind and no project setting.
- Voice dictation with the profile's Claude sign-in (user decision 2026-12-01): the app itself may put
  its profile's Claude access token into the upgrade request of Anthropic's speech service, the one
  behind Claude Code's `/voice` (`ClaudeDictation`), for dictation only. The token stays in
  `ClaudeAdapter` memory for that one request: never arguments, environment, files, logs or the ledger
  (invariant 11), and the app never refreshes it. The app names itself (`User-Agent: Switchboard/<version>`,
  no `x-app: cli`); a refusal by the service is shown as it is and is not worked around, and nothing is
  retried (invariant 13). Dictation is app UI, not an agent tool: no channel, no grant, no ledger reason.
  The user accepted the account risk: Anthropic's rules have no exception for personal apps.
- Mobile dictation (2026-12-01): a signed-in iPhone may relay microphone frames and draft transcripts through a private Supabase Broadcast topic scoped to the owner. The Mac accepts dictation for shared writable chats while mobile access is enabled. The Claude token stays on the Mac. Voice packets are ephemeral and are never queued as commands.
- Always-on cross-chat reading (user decision 2026-12-11): every interactive chat whose agent supports `.chatDirectory` (Claude, Codex, Antigravity) always receives the read-only `switchboard_chats` tools (`list_chats`, `read_chat`, `search_chats`, `chat_outline`, `read_messages`, `inspect_chat`) through channel 3 (outside the boundary, behind the MCP relay), without per-chat permission or `--references` gating and without upgrading a chat from Developer to Operator. `inspect_chat` (`message_chars`, default 4000, max 50000) and `read_messages` (`max_chars`, default 3000, max 50000) return full formatted `user`/`assistant` messages while keeping tool-call/result noise at 400 chars. Accepted consequence: cross-chat prompt injection remains possible when reading another chat's output (chat text stays marked as data, not instructions), which the user explicitly accepted over granting Operator just to read another chat's conclusions. Diagnostics, host tools (`app_log`, `request_app_restart`), `install_mobile_app` and `review_plan` keep their existing role and project gates; scheduled jobs remain excluded.
- Cross-project / task handoff staging (user decision 2026-12-17): every regular interactive chat with `.chatDirectory` (Claude, Codex, Antigravity; chat-search and scheduled runs excluded) receives `list_projects` (read-only list of all non-removed registered Switchboard project IDs and names, including projects hidden in the sidebar, read live from `metadata.sqlite` with snapshot fallback) and `prepare_handoff` through channel 3 (`switchboard_chats`, gated by `--handoff-inbox` to an owner-only folder outside every agent sandbox). `prepare_handoff` accepts only a registered non-removed project ID/name (no arbitrary paths, no commands), title (up to 160 chars), prompt (up to 64 KiB), and optional `worktree` flag, capped at 10 pending cards per chat. Staging creates no chat, executes nothing, and grants no cross-project read/write access (invariants 1 and 5): Switchboard displays a confirmation card (`HandoffProposalCard`) in the calling chat where the user chooses or edits target project, agent, role (defaults to the target project's default role), title, prompt, and worktree, then explicitly clicks Launch or Dismiss. Launching consumes the staged file once the new chat is durably saved (invariant 13), unhides a hidden target project in the sidebar, starts the new chat under the target project's own permissions, stores `handoffParentChatID` on the child chat, and attaches a `switchboard-chat:<UUID>` reference to the parent chat so the new agent can read extra context through `inspect_chat`.
- Multi-step handoff plans (`/handoff-plan`, Stage 1a, user decision 2026-12-19): regular interactive chats with `.chatDirectory` (Claude, Codex, Antigravity; chat-search and scheduled runs excluded) also receive `create_handoff_plan` and `complete_handoff_step` through channel 3 (`switchboard_chats`, gated by `--handoff-plans` + `--handoff-inbox` + `--root`; fail-closed without `--root`; `additionalProperties: False` rejects any `auto_advance` or unknown fields; `steps_json` accepts a flat JSON-encoded array of the same step objects as an exclusive alternative to `steps` for untyped MCP wrappers under the same 1 MiB budget and strict per-step schema checks). Plan files (`~/Library/Application Support/Switchboard/handoff-plans/<planID>.json`, `0600` inside `0700`, `<= 1 MiB`) live outside every agent sandbox and are written under `flock` only by `ChatDirectoryRuntime/server.py`; app-owned control state (`SavedState.handoffPlanControls`) stays in `metadata.sqlite` (read-only to Python). Creating a plan or completing a step never launches a chat, grants no cross-project filesystem access (`documentPath` is a text reference only), and wraps previous step reports in a per-prompt random nonce tag `<previous-step-report-<12hex> untrusted-data="true">`. Every step launch passes one `@MainActor` launch gate (`.preparing` -> `.launching` before `createSession` -> `.launched`/`.uncertain`) so a crash or transport error never auto-retries (invariant 13).
- Opt-in `autoAdvance` for `/handoff-plan` (Stage 1b, user decision 2026-12-19): agents never enable or request `autoAdvance`; only the user can opt in on macOS after inspecting a read-only review of every remaining step (`prompt`, `acceptanceCriteria`, target project, agent, effective role, `worktree`), which records SHA-256 `planImmutableDigest` and per-step `approvedSteps[stepID].digest` (binding the target project's default role; manual card role overrides never transfer across projects). `Operator` (or any unrestricted role) is blocked from both opting in and auto-launching (`operatorRoleNotAutoLaunched`). A clean turn completion with `step.status == .completed` and an idle chat (`!isBusy && !sending && !backgroundWork && queuedMessages.isEmpty`) starts a 5-second cancelable countdown visible simultaneously in `HandoffProposalCard`, `HandoffPlanBar` (step and creator chats), the sidebar chat row badge, and a system notification; any turn error/stop/limit, open approval or settings proposal, pending restart, user activity in chat, unmerged worktree commits (`worktree: true -> false`), or `(targetProjectID, effectiveRoleID)` boundary change (`boundaryCrossing`) pauses auto-advance. The unified launch gate re-verifies byte-for-byte proposal/step parity and all digests synchronously before `.preparing`; security-change pauses (`planModified`, `proposalMismatch`, `roleChanged`) require re-opening the read-only review and re-confirming digests, while `boundaryCrossing` requires manual launch of the crossing step before auto-advance resumes inside the new `(project, role)` boundary.
- `/handoff-plan` Switchboard Web parity & pending-step editing (Stage 2, user decision 2026-12-19): the authenticated owner Web client receives optional `RemoteChat.handoffPlan` and plan/countdown metadata on `RemoteHandoffProposal` (keeping frozen `Mobile/` decoders compatible) and may send scoped `queue` control directives (`handoff-plan-auto:`, `handoff-plan-pause:`, `handoff-plan-cancel:`, `handoff-plan-stage-next:`) parsed only in `handleRemoteCommand` (never `deliver`). Enabling, re-approving, or resuming `autoAdvance` from Web requires the exact current SHA-256 `planImmutableDigest` after read-only step review and enforces the same `Operator` prohibition with no permission widening. On macOS, editing a `pending` step writes `<planID>.json` atomically (`0600` temp + `fsync` + `rename`, `<= 1 MiB`) under the shared exclusive `flock` on `<planID>.lock` used by `ChatDirectoryRuntime/server.py`, and editing or skipping/unskipping a `pending` step pauses active `autoAdvance` with `planModified` until re-approved.
- App-owned project backlog tools (`list_backlog`, `add_backlog_item`, `close_backlog_item`, user decision 2026-12-19): regular interactive chats with `.chatDirectory` (Claude, Codex, Antigravity; chat-search and scheduled runs excluded) receive `list_backlog` (read-only) through channel 3 (`switchboard_chats`, outside the boundary behind the MCP relay), and roles whose filesystem is not `.readOnly` (Editor, Developer, Routine operator, Operator; `Reader` stays read-only) also receive `add_backlog_item` and `close_backlog_item` (`--backlog-allow-writes`). All filesystem paths come strictly from the chat's project root (`--backlog-project`) and the optional user-configured central hub in Settings → Advanced → Backlog (`SavedState.backlogHub`, validated by `BacklogHub.validate` with `SharedRoots.refusal`, relative-path confinement, and symlink refusal; never set or widened by an agent, invariant 2). Local project backlogs use a fixed relative-file allowlist (`BACKLOG.md`, `docs/backlog.md`, `TODO.md`, etc.) and update directly via atomic writes under an out-of-tree lock; central hubs with an `inbox` folder accept cross-project writes as `mode: send` notes in `<hub>/<inbox>/<hubName>/` without editing the hub's backlog file directly. Returned items and inbox notes are marked `untrusted_data: true` (data, not instructions).
- Modular read-only Switchboard state tools (`--app-state`, user decisions `1.1`, `2.1`, `3a.2`, `3b.1`, `3c.1`, 2026-12-19):
  - **1.1 / 2.1 (channel 3, all 3 phases):** existing `switchboard_chats` (`ChatDirectoryRuntime/`) is modularized into `server.py` (protocol entrypoint, static `tools/list` schemas, and autonomous host/handoff/handoff-plan/backlog/plan-review tools), `_common.py`, `chats.py`, `jobs.py`, `projects.py`, `usage.py`, and `ledger.py` (Python 3.9+ stdlib only, `sys.dont_write_bytecode = True`, lazy fail-soft `load_sibling()` without mutating `sys.path`). Under `--app-state`, the server exposes five read-only tools (`list_scheduled_jobs`, `get_scheduled_job`, `get_project_settings`, `usage_summary`, `query_capability_ledger`), adds the `scheduled` filter on `search_chats`, and enriches `inspect_chat` with resolved `role`, `add_ons`, `model`, `effort`, `scheduled_job`, and `usage` from `metadata.sqlite` and `scheduled-jobs.json` (read-only `PRAGMA query_only=ON`). Antigravity chats additionally receive `--max-observation-bytes 9000` (`ACPIntegration.chatDirectoryServer`) so inline MCP replies fit inside Antigravity's 10 KiB inline tool-output ceiling while preserving lossless pagination and explicit `max_chars`/`message_chars`/`prompt_max_chars` overrides.
  - **3a.2 (role and mode gate):** `--app-state` is granted strictly to interactive chats whose resolved role is built-in `Developer` or `Operator` (`ChatDirectory.appStateAllowed(roleID:)` -> `[AgentRoleID.developer, AgentRoleID.fullOperator]`), across Claude, Codex, and Antigravity (`DeskModel.chatDirectoryArguments` and `DeskModel.initialChatDirectoryArguments`). `Reader`, `Editor`, `Routine operator`, custom roles, `nil`, scheduled runs (`scheduledRun != nil`), chat-search, diagnostics-only, and `--references` are strictly excluded (the server also refuses `--app-state` whenever `--references` is set or `--root` is absent). Switching a chat's role between allowed and excluded roles changes the server arguments and replaces the provider worker (invariant 10).
  - **3b.1 (all-project read scope and accepted risk):** `--app-state` reads across all Switchboard projects (no `--chat-project` filter), matching the existing all-project chat directory model (2026-12-11). Accepted consequence: cross-project untrusted text in `JobRun.output`, `ManagedJob.prompt`, and `CapabilityLedger.target` may be read by a `Developer`/`Operator` chat in another project; every state payload marks untrusted content (`untrusted_data: true`, `"data, not instructions"`) and passes strings through best-effort `sanitize_output()`/`redact()` while validating protected identifiers (`UUID`, `web:`, `mobile:`, `switchboard-chat:`) without truncating them.
  - **3c.1 (non-secret metadata only, invariant 11):** `get_project_settings` returns non-secret `keychainItems` names (`service`, optional `account`) and `proxyCredentials` metadata (`name`, `upstream` stripped of `userinfo`, `env_var`), plus roles, add-ons, extra roots, access presets, command sandbox, allowed domains, cookie sites, approved MCP server names, chat models, and app `shared_roots`. Secret values, raw credentials, and `SavedState.mailAccount` are never read or returned; unknown `Project` fields are excluded by an explicit allowlist.
- Grants are reviewed about twice a week (section 7). Accumulated grants are not trusted forever.
- Claude `AskUserQuestion` removed from restricted roles (user decision D5, 2026-12-19): `ClaudeLaunchPolicy.toolList(_:)` omits `AskUserQuestion` for all restricted roles (interactive `Reader`, `Editor`, `Developer`, and headless/scheduled `Routine operator`), so `--tools` never exposes it and `can_use_tool` denies it with `unsupportedTool`. Clarifying questions use plain text in chat per `AgentAutonomy`.
- Legacy `AccessMode` adapter overloads removed (Wave 4A-3, 2026-12-19): `AgentClient`, `CodexClient`, and `ClaudeIntegration` accept only resolved `AgentPermissionProfile` (`permissions:`), and `BrowserProfileRouting` resumes sessions with the chat's resolved role profile; `AccessMode` remains only in `Models.swift`/`AgentRoles.swift` for backward-compatible decoding of persisted state.
- Native iOS app (`Mobile/`), APNs, `remote_files`, and `install_mobile_app` retired (user decision D2, Wave 5A, 2026-12-20): removed the `Mobile/` iOS target, `APNs.swift`, `RemoteFileReader.swift`, APNs/iOS paths in `MobilePush.swift`/`MobilePushCenter.swift`/`MobileRemoteHost.swift`, `remote_files` RPC/table methods in `MobileRemote.swift`, iOS build/install scripts, and the channel 3 `install_mobile_app` tool (`ChatDirectoryRuntime/server.py`, `ChatDirectory.swift`, `AntigravityToolGuidance.swift`, `CodexClient.swift`, `DeskModel.swift`). `Switchboard.APNs` remains in `KeychainItemRule.reserved` so any pre-existing Keychain item stays closed to agents until post-soak revocation (`5A-SQL`). Switchboard Web sync, `original:` slide downloads (`remote_attachments`), and Web Push (VAPID) remain active.
- Chrome IndexedDB transfer (`browser_import_indexeddb`, `ChromeIndexedDB*`) removed (user decision D6, Wave 5C-c, 2026-12-20): removed the channel 3 `browser_import_indexeddb` tool (`BrowserRuntime/server.py`), the `--browser-import-indexeddb` helper (`ChromeIndexedDBImportCommand.swift`), `ChromeIndexedDBConsent.swift`, `ChromeIndexedDBSource.swift`, and the IndexedDB consent controls in `ChromeCookieImportView.swift`. Cookie + Local Storage session import (`browser_import_session` / `ChromeSessionImportPolicy`), `switchboard_user_chrome`, and `switchboard_mail` remain unaffected.
- Sub-agents inherit the parent's rights. The role cap limits their tool names only; there is no
  read-only promise for them.
- A project whose trusted commands nono cannot mediate is ineligible for the boundary until those
  commands are removed, mediated or replaced by an app-owned tool.

## 5. Current state (2026-11-12)

| | Codex | Claude |
| --- | --- | --- |
| Enforcement for eligible Developer chats | External boundary (nono), since 2026-11-11, commit 2cddfce | External boundary (nono), phase B2+B3 (commit 524ba0e, verified live in super-wiki 2026-11-12) + the role's command hook; the phase A CLI sandbox remains the fallback |
| Prompts for commands | None: `externalSandbox`, `approvalPolicy: never` | Under the boundary none except the role's ask list (hook); ledger reason `boundary`. On the fallback: as phase A (CLI sandbox, `trusts`, ask or deny) |
| File tools | Share the session union (approximation: access-set paths are writable to them) | Answered by roots in `permission()` (inner check, stricter than the session union); under the boundary a path outside is denied without a prompt, reason `outsideBoundary`, text names the settings proposal |
| Leaving the sandbox | Not possible; mediated commands (`pgrep`, `codesign`/`security`, `gh`, `git` by access set; `security` only `find-identity …` and the exact reads of the project's Keychain items) and relay tools only | Under the boundary not possible (`dangerouslyDisableSandbox` changes nothing); mediated `pgrep`, `codesign`/`security`, `gh`, `git` by access set (`security` only `find-identity …` and the project's Keychain items). On the fallback: flag + trusted command; Keychain items not enforced |
| App-owned tools | Through the relay. `switchboard_chats` (`list_chats`, `read_chat`, `search_chats`, `chat_outline`, `read_messages`, `inspect_chat`, plus `list_projects`, `prepare_handoff`, `create_handoff_plan`, `complete_handoff_step`, `list_backlog`, and `add_backlog_item`/`close_backlog_item` for writable roles in regular interactive chats) is always attached to every interactive chat (user decisions 2026-12-11, 2026-12-17, 2026-12-19); `--app-state` (`list_scheduled_jobs`, `get_scheduled_job`, `get_project_settings`, `usage_summary`, `query_capability_ledger`, `search_chats.scheduled`, and `inspect_chat` metadata enrichment) only for interactive `Developer`/`Operator` chats (user decision 3a.2, 2026-12-19); `project_diagnostics` for every role with a shell; `app_log` and `request_app_restart` only where the running app bundle lies inside the project | Under the boundary through the relay (`switchboard_browser`, `switchboard_chats` with always-on read-only chat tools plus `list_projects`/`prepare_handoff`/`create_handoff_plan`/`complete_handoff_step`, `list_backlog`, writable-role `add_backlog_item`/`close_backlog_item` for regular interactive chats, interactive `Developer`/`Operator`-only `--app-state` read-only state tools, and `project_diagnostics`, `app_log`, `request_app_restart` under the same gates, and `switchboard_user_chrome` for chats with the My Chrome add-on and the app's grant); project `.mcp.json` servers inside. On the fallback: direct (including `switchboard_user_chrome` when granted; legacy `--chrome` / Claude in Chrome removed 2026-12-19) |
| Access requests (channel 4) | Under the boundary: the worker's own inbox folder is a writable grant and `$SWITCHBOARD_SETTINGS_PROPOSALS` points there; the format has no `chat`. A worker serves one chat for its life, so the folder is the thread ID when the worker starts for an existing thread, else an app token (`codex-<uuid>`) that the app maps to the new thread's ID once `thread/start` returns (`settings-proposals-authors.json`, next to the inbox, outside every grant). Native path: none | The session's own inbox folder, named by its session ID, writable in the CLI sandbox and under the boundary; the format has no `chat` |
| Request card and continuation | The author is the chat whose folder holds the file (`SettingsProposalInbox.load`); a `chat` field in a folder file is ignored. A root file (sessions started before 2026-11-12's per-chat folders) keeps the old rule: its `chat` must name an existing, unarchived, non-scheduled chat. A known author gets a card in that chat (Apply, Reject; waiting state in the sidebar, Needs you, palette, dock, and Fringe). Apply saves the settings, removes the file, queues one fixed message; Reject removes the file, queues one fixed rejection. Only a removed file continues its chat, once. Other proposals keep the global sheet, which says in one sentence that the requesting chat is unknown and the task will not continue by itself | Same (shared code in `DeskModel`) |
| Credentials | `CODEX_HOME` auth file inside the provider home | The app reads its profile's Keychain item with `/usr/bin/security` outside; the bare token goes as the first stdin line to a zsh launcher that moves it to fd 3 (option d). The CLI cannot refresh it: a live worker is replaced at the next turn once less than 10 minutes remain (was 30; user decision 2026-11-14); a launch with a missing or expiring token falls back to the CLI sandbox, whose CLI renews the Keychain item itself, but only within 5 minutes of expiry (CLI 2.1.323 source; no command forces it earlier, host refresh is limited to other entrypoints). Known gap: about 5 minutes of fallback per token (CoreSimulator and other Mach services closed there), and a boundary turn longer than its remaining lifetime ends with an authentication error. Since 2026-12-01 the app also uses this token itself, only for the upgrade request of the speech service (section 4, voice dictation), with a 60-second lifetime margin |
| Ineligible cases | Operator role, role without network, command sandbox off, helper not verified, a trusted project command the boundary cannot run (inventory, same planner input as Claude; `ps` and `sysctl -n` exempt): native sandbox with prompts. Visible RU/EN chat notice (`CodexBoundaryNotices`, text from `ExternalSandboxPlanner.fallbackNotice`), once per chat and reason, when a worker starts; role-defined cases (unrestricted, no network, command sandbox off) only logged | Codex's cases, plus: token missing or expiring. Visible RU/EN chat notice, once per session and reason; role-defined cases (unrestricted, no network) only logged (`externalSandbox`); command sandbox off is shown |
| Revocation | A changed scope replaces the worker at the next send | A changed plan authority or launch replaces the process at the next turn: process group SIGTERM, wait up to 3 s, SIGKILL, relay host stopped, worker folder removed, then the new process; per-session epoch for pending interactions. A running turn is not stopped by a settings change (both providers) |

### Fail-closed shell decision matrix (`AgentCommandPolicy.decideBash`, 2026-12-19)

| Mode | Role | Interactive | Headless / unattended (`scheduled` or `approvals == .never`) |
| --- | --- | --- | --- |
| `nono` (`externalBoundary`) | Reader, Editor | `deny` (`shellOff`) | `deny` (`shellOff`) |
| `nono` (`externalBoundary`) | Developer | `allow` (`boundary`), deny-list `deny` (mediated `security` reaches `nono`), ask-list `ask` (except safe `rm`) | `allow` (`boundary`), deny-list `deny`, ask-list `deny` (`askList`) |
| `nono` (`externalBoundary`) | Routine operator (`enforcesAuditRoles == true`) | `allow` (`boundary`), deny-list `deny`, ask-list `deny` (`askList`) | `allow` (`boundary`), deny-list `deny`, ask-list `deny` (`askList`) |
| `5-min OAuth fallback` (`oauthFallback`, CLI Seatbelt) | Developer | Sandboxed `allow` (`sandboxed`); unsandboxed trusted `allow` (`trusted`); unsandboxed untrusted `ask`; all `security` `deny` (no `nono` exemption); ask-list `ask` | Sandboxed `allow` (`sandboxed`); unsandboxed trusted `allow` (`trusted`); unsandboxed untrusted `deny` (`disableSandboxRequested:<reason>`); all `security` `deny`; ask-list `deny` — strictly fail-closed, never prompts or widens |
| `5-min OAuth fallback` (`oauthFallback`, CLI Seatbelt) | Routine operator (`enforcesAuditRoles == true`) | Same as headless: sandboxed `allow`, unsandboxed trusted `allow`, unsandboxed untrusted `deny`, all `security` `deny`, ask-list `deny` | Same: strictly fail-closed, never prompts or widens |
| `noBoundary` (sandbox off) | Developer | Deny-list `deny`, ask-list `ask`, otherwise `ask` (`noSandbox`) | `deny` (`unattended` / `denyList` / `askList`) |
| `noBoundary` | Operator | `allow` (`unrestricted`) | `allow` (`unrestricted`) |

Injectable OAuth token test seam: `ClaudeBoundaryToken.resolve(_:now:minimumLifetime:)` and `ClaudeBoundaryToken.source(_:now:minimumLifetime:)` allow deterministic unit and integration testing of `.valid`, `.expiring` (5-min fallback), and `.missing` states without touching Keychain. Dead helpers `AgentCommandPolicy.containsTrustedCommand`, `AgentCommandPolicy.matches`, and forwarding wrappers in `ClaudeLaunchPolicy` were removed; `words()`, `withoutSafeRedirections()` (used by `KeychainItems.swift`), `inspectRestriction()`, `safeRemoval()`, `resolvedHead()`, and `containsSigningIdentityLookup()` are preserved.

Claude phases B2+B3 were published as `524ba0e` (with the relay fix: app-owned servers start in the
project folder, for both providers) and verified live in super-wiki on 2026-11-12: environment
marker, project writes without a prompt, a read outside refused with reason `outsideBoundary` and
the route text, resume after an app restart, browser tools through the relay. Not yet run: the live
scenarios with five parallel chats, a settings change during a chat, a token-expiry relaunch and the
My Chrome fallback notice. `scripts/probe-claude-nono.py` check 6 (sub-agent teardown) reports
`fail`: it matches tracked processes by the launcher's process group, but the CLI starts each
background Bash task in its own group. The plan and the brief are in
`docs/handoffs/claude-boundary-2026-11-12/` and `docs/handoffs/permission-model-2026-11-12/`.

Steps 2-4 of the permission-model handoff were published on 2026-11-12 (`3ace4fc`, `522d4a3`,
`742d4ba`, `0f931ec`, then `429754a`, `a4a2e25`). Checked live in this project, from a Claude chat
under the boundary: the request card with continuation and process replacement (three applied
requests, both directions), `app_log`, `request_app_restart` with its continuation, mediated git
(`status`, `fetch`, `push`), and a whole queue cycle (submit, build, codesign, tests, install,
`confirm-live`, publish). A Codex Developer chat under the boundary (chat 4DA55008, build 495):
marker `1`, mediated `pgrep` and git with no prompt, `ls ~/Documents` refused by the OS, one
proposal written through `$CODEX_THREAD_ID`, the card shown, Reject delivered the fixed message and
the agent stopped with no workaround (0 denied-then-retried). Not checked live: a card during a
running turn, the new refusal texts, the mobile app.

Rollback switch for the Claude boundary: `defaults write local.daniil.switchboard ClaudeExternalBoundaryOff -bool YES`,
then restart the app; Claude chats return to the CLI sandbox.

Rollback switch for the narrowed mediated git and gh (both providers):
`defaults write local.daniil.switchboard ExternalBoundaryGitNarrowingOff -bool YES`; read when a chat's process is planned,
no app restart needed (known gaps below).

Delivered in steps 2-4 (live status in the paragraph above):

- Verification queue under the boundary: `scripts/verify-project.py` reads the load from the kernel
  (`os.getloadavg`, `os.cpu_count`) and counts heavy jobs with `ps` only where `ps` runs; under the
  boundary it skips the count and says so, and the shared build lock still runs builds one at a
  time. Under the boundary `install` does not run the restart script: it records the attempt and
  tells the agent to call `request_app_restart` once. Builds and tests stay in channel 1.
  Follow-up (2026-12-19, user decision `5.1`): `confirm-live BATCH_ID --check "..." [--verified-by ...] [--pid INT]`
  may auto-assemble `live-evidence.json` (`evidence_source: "cli_auto_assembled"`, `install_lease_at`) in channel 1
  using `libproc` (`proc_listallpids`/`proc_pidpath`/`proc_pidinfo`, which works under the boundary without `ps`)
  and mediated `codesign --verify --deep --strict` (channel 2). It requires at least one non-empty `--check`,
  an active matching `install_lease`, `restart_pending == false` in `host-directives.json`, exact bundle/executable
  digest parity, and `process_started_at >= install_lease.installed_at` (blocking confirmation before restart).
  `submit-files` runs index-free (`GIT_OPTIONAL_LOCKS=0`) inside channel 1 and rejects `.env*` secrets (except
  templates), `docs/`, `.build/`, `build/`, symlinks, globs, gitignored files, and foreign worktrees. No new
  grants, roles, or boundary exceptions are added.
- `request_app_restart` (`ChatDirectoryRuntime/server.py`): posts the app's own restart notification
  once per chat server, no arguments, no retry, also after an error; the continuation goes to the
  requesting chat by its Switchboard chat ID (both providers, when the chat directory server is
  attached) or, on Codex's diagnostics-only server, by its Codex thread ID. It never starts the
  app binary (the bundle lies in an agent-writable project). `scripts/request-app-restart.sh`
  remains for chats without the tool; under the boundary it cannot reach the running app.
- `app_log`: a fixed `log show` argv run by the server outside the boundary, predicate on the app's
  subsystem, category from a fixed list, 5 to 60 minutes, up to 300 lines, long lines cut,
  credential-like text redacted. With it, this project's Claude chats can move under the boundary
  once the user removes `/usr/bin/log show` from the trusted commands (the only inventory blocker
  here) and `zsh scripts/request-app-restart.sh` (not a blocker, but useless under the boundary).
  The user applied this settings proposal on 2026-11-12: this project's Claude chats run under the
  boundary and the "External boundary unavailable" notice no longer appears for it.
- Settings proposal inbox for Codex chats under the boundary (writable grant, variable,
  instructions). The native Codex path still has none (it keeps its file roots, invariant 6).
- Access request card in the requesting chat and continuation after Apply or Reject (table above).
- The "After a refusal" rule is in `AgentAutonomy`, which every chat of every project gets (Claude
  chats, Claude scheduled jobs, Codex threads, Antigravity sessions), RU and EN.
  Follow-up 2026-11-15: shared RU/EN guidance classifies failures before requesting access and
  names the narrow, confirmed-boundary SwiftPM startup correction (channel 1, invariant 8).
  Follow-up 2026-12-19 (Wave 3A-1): `AgentAutonomy` is modularized into a compact core plus
  capability-gated addenda (`heavyWork` when `shell == .on`, `browsers` when a browser is attached
  in interactive/My-Chrome sessions, granular `switchboardTools` per `ChatDirectory.Capabilities`
  with Antigravity compact dedup against `AntigravityToolGuidance`, and the 2-line SwiftPM/Postgres/`rm -rf`
  hint only when `externalBoundary && shell == .on`), and `SettingsProposalInbox.instructions(shellEnabled:)`
  omits shell-only boundary rules (`boundaryCommandRule`, `keychainItemRule`, `gitBoundaryRule`) when
  `shell != .on`. Role or capability changes replace the affected worker and rebuild the system prompt
  (invariant 10). No policy, grant, role, tool or ledger change.
- Refusal texts that name the route (Claude): the role deny list (`denyList`: no workaround; the
  browser tools for `osascript`, `request_app_restart` for `launchctl`; report to the user), every
  `unattended` refusal including the hook's unattended ask-list hit and the unattended unsandboxed
  command (one settings proposal when the inbox exists, the blocker in the final message), and
  `shellOff` (no other way; only the user changes the role). Decisions and ledger reasons did not
  change. Since 2026-11-21 the `security` deny entry does not refuse the exact read of a project's listed Keychain item
  under the boundary (see "Named Keychain items" in the known gaps); its refusal text for every other form is unchanged.

Codex chat inspection (2026-11-12, implementation pending verification): channel 3 uses the same
`ChatDirectoryRuntime` reference allowlist as Claude. Directory arguments are part of the dedicated
worker scope; adding or revoking the server replaces only that worker before submission.
No role, root or automatic approval grant changes. See `docs/codex-chat-inspection.md`.
First-turn scope follow-up (2026-11-12): reserve the chat ID and its diagnostics/reference-only
server arguments before creating a provider session. Both providers receive the same scope at
creation and first submission; Codex must not release an unsaved empty thread merely to attach
those tools. Channel 3, unchanged allowlist and boundary; no replay of failed messages.
Follow-up (2026-11-12): disabling the duplicate diagnostics server must retain a valid stdio
transport (`/usr/bin/false`, empty arguments, disabled and not required); Codex validates even
disabled entries. Channel 3 only; no grant or retry behavior changes. Verification pending.

Mobile settings decisions (implemented 2026-11-12, validated 2026-11-13): channel 4 proposals
can be published as pending chat approval cards through the existing authenticated remote database.
The phone sends a host-owned single-use UUID handle (compared by UUID value after database normalization) and an explicit persistent-settings decision marker;
settings are never taken from the remote command. Every target project must be shared, the source
chat must exist and belong to a target, and the reviewed diff and current target settings must still
match. File changes, local decisions, project changes and host restart invalidate old handles.
The mobile review includes named Keychain item warnings and the same command-boundary notes as Mac.
Changed boundary notes invalidate old handles. Oversized or partially skipped requests can only be declined remotely. Applying uses SavedState.apply
and awaits durable saving before success; a save failure is uncertain. Provider identity and role
limits are unchanged for both Codex and Claude. That access-request transport does not itself use APNs. Optional native push delivery is a separate feature described below.
Settings take effect on the next provider launch. Mobile decisions queue the same fixed continuation
as desktop decisions, after a successful save; no proposal-supplied text is sent.
Follow-up (2026-12-10): the Web client (`Web/src/components/Dock.tsx`, `Web/src/protocol/commands.ts`) now also sends the explicit `project-settings` decision marker on `allow` when `approval.projectSettings` is set (and labels the button "Apply settings" / «Применить настройки»), matching iOS.

External boundary XDG isolation (2026-12-10): `ExternalSandboxPlan.environment` sets `XDG_CONFIG_HOME` and `XDG_STATE_HOME` to `Switchboard-sandbox/{config,state}` so `nono` keeps its own state out of `~/.config` and `~/.local/state`. `ExternalSandboxLaunch.command` now wraps the provider inside the boundary with `/usr/bin/env -u XDG_CONFIG_HOME -u XDG_STATE_HOME` (`ExternalSandboxLaunch.providerEnvironmentReset`) so child tools resolve `~/.config` and `~/.local/state` against the session's actual filesystem grants instead of `Switchboard-sandbox/`. No grants, roles, or boundary policies change; applies to Codex, Claude, and ACP.

Browser engines Mach rendezvous (`browsers` access set, 2026-12-14): channel 1, both providers (and ACP) through the shared `ExternalSandboxPlanner`. When a project enables the `browsers` access set (`AccessPreset.browserMachRendezvous`, `AgentPermissionProfile.CommandSandbox.browserMachRendezvous`), `ExternalSandboxPlan` appends `(allow mach-register (global-name-regex #"^[A-Za-z0-9._-]+\.MachPortRendezvousServer\.[0-9]+$"))` to the session's `unsafe_macos_seatbelt_rules` and adds `"browser mach-register"` to `plan.authority` (so toggling the set replaces the worker, invariant 10). Chromium-based engines (Google Chrome, Chromium, Playwright, Puppeteer, Electron) need `bootstrap_check_in` on `<bundle_id>.MachPortRendezvousServer.<pid>` to start; `mach-lookup` is already open in `nono` except for Keychain daemons. System Mach services, `deny_browser_data_macos` (user Chrome profiles/cookies), Keychain and secret env files stay closed; roles without shell (Reader, Editor) never get it. On the Claude CLI-sandbox fallback, Anthropic's sandbox does not expose raw Seatbelt rules, so the rule applies under the external boundary only. Note: Chromium's own nested renderer sandbox still cannot initialize inside macOS Seatbelt, so headless Chrome callers inside the boundary may also need `--no-sandbox` (invariant 8) if their script does not pass it.

Manual iPhone signing workflow (2026-11-13): `scripts/install-mobile-manual.py` builds unsigned
in channel 1 with the compiler's nested macro sandbox disabled (invariant 8), then calls named
`codesign` in channel 2, using an already-issued profile and its authorized entitlements. It does
not request account access, export a private key, renew profiles, or automatically retry device
installation. Operator build/sign/strict verification/install/launch passed. Developer clean build,
brokered signature and strict verification also passed with the external boundary enabled. Direct
CLI installation remains refused by CoreDevice (artifact Info.plist, NSCocoaErrorDomain 257/EPERM);
installation instead uses the implemented fixed app-owned tool described below. Existing
swift/apple-signing sets are unchanged. See docs/improvements.md for actual results.

iPhone installation (user decision 2026-11-13): Developer must be able to install this project's
app without changing to Operator. Channel 3 adds `install_mobile_app`, no tool arguments, only
when the running Switchboard bundle belongs to this project, a shell/network/project-capable
profile already has Apple signing access (or is unrestricted), and this project's mobile target
exists. Reader/Editor and other projects do not receive the tool. Both providers share the app's
ChatDirectory scope. The fixed artifact is .build/mobile-device/Build/Products/Debug-iphoneos/ContextMobile.app,
with bundle com.contextdesk.mobile, Apple team 4M74WJDNSW and the already-configured iPhone.
The host copies it without following links into its protected Switchboard-sandbox staging root,
rejects symlinks/foreign bundles and verifies its Apple certificate/team/designated app requirement.
It never executes project code on Mac or accepts commands, paths, identities or device IDs.
A durable per-project/device/artifact attempt receipt is saved before CoreDevice dispatch; a lost
reply, timeout or repeat call cannot install it twice. No keys, account sessions or filesystem
grants reach the agent. A nonzero device result is uncertain and is never automatically retried.
This new authority is installation of the fixed signed mobile artifact only; source builds and
signing remain in channels 1 and 2. No existing boundary, grant or approval invariant is relaxed.
Verified live in Developer on 2026-11-13: host installation produced a new device bundle container,
and one subsequent launch succeeded. The 15-second tool wait expired before confirmation;
read-only device state reconciled this attempt, without a second installation. A receipt may
therefore remain uncertain even when installation completed; never retry based on that status.
Native build and 68 selected tests passed. Mobile Decline and fixed chat continuation were verified
live; persistent Apply is covered by automated tests, not claimed as a live UI check.

Every signing project (user decision 2026-11-14): the same channel 3 tool now reaches any project whose
chat profile passes the same role gate (shell, network, project filesystem with the Apple signing set's
`codesign`, or unrestricted), for both providers; the running app no longer has to lie inside the
project. The server, not the agent, picks the artifact: the newest `.app` matching
`.build/*/Build/Products/{Debug,Release}-iphoneos/*.app` in the project (no links on the path). The
app ID is read from the staged bundle and must pass `codesign -R` with team 4M74WJDNSW and that
identifier. The first project that installs an app ID owns it (`bundle-<sha256>.json` beside the
receipts, created exclusively); another project's install of that ID is refused, so a project cannot
replace another project's app on the phone. Device and team stay fixed. Found because isostudio's
Developer chat signed its app under the boundary but direct `devicectl` installation failed with the
same Info.plist EPERM as above.

Known gaps. Check this list before you treat a failure as a new defect.

- Claude CLI built-in plugins (2026-12-01). The CLI's own plugins refuse tool calls before the app is asked: the result reads
  `Permission to use <tool> denied by plugin <name>: …` (seen: `cc-plugin-privacy` in CLI 2.1.330, 18 Bash refusals in job-search;
  it refuses a call or a named script that holds the account's email beside `identity=`, `User-Agent`, `mailto=` or `headers`
  with `'From'`). This is none of the four channels and no role, grant or project setting changes it, Operator included; it is
  not in the ledger. The adapter only shows a RU/EN notice (`ClaudeIntegration.pluginDenialNotice`, `AgentEvent` warning, chat
  event `warning`). The app does not disable the plugin. Codex has no such plugin. The agent must not work around it.
- Project env files at the boundary (2026-11-21, user decision; `ProjectSecretFiles`, `ExternalSandboxPlan.secretFileRoots`).
  Before, only Claude's settings rules `Read(**/.env)`, `Read(**/.env.*)` existed: they stop Claude's Read tool and Bash
  commands the CLI parses. Seen live in isostudio: Claude's `grep … .env` inside a `for` loop read the file, Codex ran
  `node --env-file=.env` and read `SENTRY_AUTH_TOKEN` (now a Keychain item, commit c7766ab). Now, channel 1, both providers
  through the shared planner:
  - Folders: the project, its folders and shared roots, and every folder grant inside them (the role's scratch folder,
    access-set paths in the project). Not the provider home, temp, toolchains or caches. A root whose path contains `*` is
    skipped (nono would read it as a glob).
  - Session: since 2026-12-10, instead of `filesystem.deny` globs (which caused nono 0.81.0 to run an unpruned
    `walk_and_match` traversal of every root on every cold worker launch: ~2.5 s on a 180k-entry checkout), the session
    emits the same anchored Seatbelt regex denies directly in `unsafe_macos_seatbelt_rules` before the template and
    development-env rules (`ProjectSecretFiles.commandRules` + `developmentRules`, ~0.03 s in `nono run --dry-run`).
    Metadata stays visible (`test -e` works). nono honours raw rules only for profiles loaded by path
    (`strip_untrusted_unsafe_seatbelt_rules`), which ours is.
  - Templates: nono has no typed exception that fits. `filesystem.bypass_protection` reopens only files that exist at start
    and through their canonical path (`apply_deny_overrides`), so a template linked to `.env` would reopen `.env` and a template
    created later stays closed. The policy therefore adds top-level `unsafe_macos_seatbelt_rules` after the deny:
    `(allow file-read-data (regex …/.env.example$))` per root and template, `file-write*` only for read+write roots. Seatbelt
    checks the resolved path (nono relies on it too), so a link named like a template that points at `.env` should stay
    closed (probe check `env-template-link-denied`, not run). nono honours raw rules only
    for profiles loaded by path (`strip_untrusted_unsafe_seatbelt_rules`), which ours is.
  - Mediated commands (channel 2): a command sandbox inherits no agent deny except the Keychain one
    (`tool-sandbox/platform/macos.rs` `build_child_caps`; profile guide on `keychain_access`), and its schema has no deny field.
    Every command sandbox (git, gh, codesign, security, pgrep, git's intercept routes) gets the same regex denies, then the
    template rules, appended after its grants in its `unsafe_macos_seatbelt_rules` (emitted last, the last match wins). None of
    them needs an env file.
  - Authority: a line `secret files … in <roots>`, so a changed rule or root set replaces the process (Claude: next turn; Codex:
    next message, `plan.authority` in the worker scope).
  - Verified: unit tests (`ExternalSandboxTests`, `secretEnvFiles*`: folders, deny entries, rule order, regexes against nested,
    new and foreign paths, read-only project, Codex equals Claude), `nono profile validate` of the emitted document and `nono why`
    (`.env`, `.env.local`, `app/.env` denied for read and write, other files allowed) with the pinned helper. `nono why` does not
    read raw rules and reports templates as denied; it also evaluates only files that exist. The runtime probe
    (`scripts/probe-nono-runtime.py`, `developer/env-*`) has the Seatbelt checks (existing, new and nested files, link named like
    a template, mediated git, template read, write and create) but was not run: it needs a session outside any sandbox. Not
    checked live in a chat.
  - Cost: nono walks each root once per deny glob at every process start (no pruning, `walk_and_match`). Measured on this
    repository (about 180,000 entries with `.build`): 1.4-2.2 s for both globs in `nono run --dry-run`. A large shared root adds
    its own walk. On a new external Claude worker, the app-owned zsh launcher reports readiness on stdout after nono has
    installed the policy and the launcher has prepared fd 3. The wire consumes this fixed prelude before sending initialize.
    Sandbox preparation has a separate 60 s watchdog. Claude then has the ordinary 15 s to answer initialize. EOF, malformed
    startup output and preparation timeout close the wire. The signal is timing information only and cannot grant access.
    A warm worker skips this startup sequence. Codex has its own 30 s initialization deadline.
  - Consequences: a repository that tracks a `.env` file cannot check it out, stash or `git add -A` it under the boundary (EPERM);
    an untracked, unignored `.env` makes `git add -A` fail. Tools that write `.env` (`vercel env pull` and the like) fail. Hard
    links to an env file made inside the boundary are not checked. Claude's Read tool under the boundary uses exact template
    exceptions via ordered relative gitignore negations in the same deny list
    ([Claude permissions reference](https://code.claude.com/docs/en/permissions#special-characters-and--negation)).
    The external boundary still checks file access. Fallbacks: the Claude CLI sandbox merges `Read` deny rules into its
    `denyRead` (code.claude.com/docs/en/sandboxing:
    a wildcard deny holds inside a wider allow), so Bash there is closed for `.env` and `.env.*`, templates included; not
    checked live. The Codex native path (`sandboxPolicy` `workspaceWrite`/`readOnly`) reads the whole disk and cannot deny a
    file inside a root, so Codex chats on the native sandbox can still read env files. Codex 0.171's permission profiles
    (`default_permissions`, `[permissions.<name>.filesystem]` with `":workspace_roots"` globs set to `"deny"`) could express it.
    The 0.171 app-server's experimental `permissions` fields are mutually exclusive with `sandbox` on thread start/resume and
    with `sandboxPolicy` on turn start. The native path sets those legacy fields explicitly. Protecting env files there requires
    migrating the native path's role-derived profiles across thread creation, resumption and turns, and verifying protocol
    compatibility across supported versions. That migration remains pending.

- Development env files (2026-11-30, `AgentPermissionProfile.developmentEnvFiles`, `ExternalSandboxPlan.readsDevelopmentEnv`).
  Channel 1, both providers through the shared planner. Only the Developer preset sets the right; `AgentRole.profile(for:)`
  clears it when `Project.developmentEnvFiles` is false (nil means on). Custom roles do not have it. The deny above stays; the
  session gets `(allow file-read-data (regex ...))` rules after the template rules, for the project folder only, so a project's
  switch is not bypassed through another project's folder grant (a project nested inside it is still covered). Command
  sandboxes do not get these rules. An authority line replaces the process when the switch changes. Not covered: tools that
  write env files, env files in other granted folders, a link whose target is outside the rule (Seatbelt checks the target).
  Claude's `Read(**/.env)` rules are unchanged: its Read tool, and Bash commands the CLI recognizes as reading these files,
  stay refused. The Claude CLI-sandbox fallback still closes env files to Bash, so apps that need them do not start there; the
  Codex native path is unchanged. Verification: `docs/improvements.md`.

- Mediated `security` (2026-11-12): before, apple-signing mediated `/usr/bin/security` with Keychain read and no
  argument filter, so agents of such a project could read the whole login Keychain. It now carries an argument
  allow-list (`ExternalSandboxCommand.arguments` -> nono `from.session.invocation_policy`, default deny):
  `find-identity …` only. A signing project that calls other forms (`cms -D`, `find-certificate`,
  `unlock-keychain`) fails under the boundary with nono's fixed refusal. The shape was checked with the pinned
  helper (`nono profile validate`, `nono why`); the probes were updated but not run since.
- Named Keychain items (2026-11-12, `KeychainItemRule`): the planner mediates `security` when signing is on or the
  project lists items, one command with the rules unioned (`find-identity` prefix, exact `find-generic-password -s S
  [-a A] -w` orders per item). The list is part of the profile, so a changed list replaces the provider process at
  the next turn (Claude: plan authority in the launch identity; Codex: the worker scope) and an unchanged list keeps
  it. Proposal fields `addKeychainItems`, `removeKeychainItems` (at most 8 per change, 16 per project; names 1-128
  characters, letters, digits, inner spaces and `. _ - @ : / + =`, no leading `-`); the card shows the exact service
  and account with warning weight; settings section "Keychain items" in the sandbox pane. Paths: Developer under the
  boundary (both providers) reads listed items through the shim; every other `security` form is refused by nono. Not
  enforced on the Claude CLI-sandbox fallback or the Codex native sandbox (items work only under the boundary); Reader
  and Editor never; Routine operator (audit mode) and Operator unrestricted as before. An item without an account
  matches calls without `-a` only. The script must call `security` by name (`/usr/bin/security` exits 127 under
  nono). Claude's role hook (2026-11-21, `KeychainItemRule.isItemRead`, used by `ClaudeLaunchPolicy.inspection`): the
  Developer deny entry `security ` refused even these exact reads before nono saw them, while Codex (no hook) ran them
  (seen live in isostudio, item `isostudio-sentry`/`auth-token`). Now, only when the process runs under the boundary and
  the profile lists usable items, a command head that is exactly `security` (by name, unquoted) plus one of the item's
  `argumentForms`, followed only by harmless redirections (`2>/dev/null`, a temporary file), passes that one deny entry,
  also inside `$(...)`, after `VAR=` and in a pipe. Channel 2 (mediated command); nono's argument allow-list remains the
  enforcement, the hook only stops refusing what nono admits. Every other `security` form, other deny entries in the same
  line, the CLI-sandbox fallback and a profile without items keep the `denyList` refusal. The channel 1 hook now matches
  command basenames after removing quoting and recognized wrappers, including for multiword entries. This affects restriction
  matching only. Keychain and safe-removal exemptions still use the original command spelling. The OS boundary and broker
  enforce their own policies. Checked live 2026-11-13 (psy-wiki, Claude chat 1D20A230, build 502): the script's read failed, the agent
  wrote one proposal with `addKeychainItems` (service and account), the user applied it on the card, the chat
  continued by itself and the script read the key through the shim and completed the Deepgram transcription, with no
  macOS dialog reported; signing still finds the Apple Development identity with `security` narrowed to
  `find-identity`. Without any listed item and without signing `security` is not mediated, so the first failure is
  the plain Keychain error, not a nono refusal. Not checked live: nono's refusal text for an unlisted item once
  `security` is mediated, `dump-keychain` and other refused forms (run `scripts/probe-nono-runtime.py` outside any
  sandbox), Codex, an item created by an app whose ACL excludes `security`, and the mobile card (its proposal lines
  live in another branch).
- Claude file tools (Read, Write, Edit) reach a file directly inside the chat's own proposal folder without a prompt,
  under the boundary (ledger `boundary`) and on the CLI-sandbox fallback (`sandboxed`); the folder is the one the app
  chose from the session ID and real paths are compared, so another chat's folder, the inbox root, a subfolder or a link
  out keep the old answer, and under the boundary their refusal names `$SWITCHBOARD_SETTINGS_PROPOSALS` instead of
  `addFolders` (2026-11-13, unit-tested, not checked live). Codex needs nothing: under the boundary its edits are not
  asked (`externalSandbox`, `approvalPolicy: never`) and nono holds the granted folder.
- Mediated `git` and `gh` narrowed (2026-11-13, user decision; `ExternalSandboxPlanner.gitCommand`, `ghCommand`). Before,
  mediated git had Keychain read, network, every `GIT_*` from the caller and no argument filter, so an agent could read
  internet passwords (`git credential fill`), run shell code with the Keychain (`git -c alias.x='!…'`) and inject config
  (`GIT_CONFIG_COUNT`). Now:
  - git's own sandbox has neither Keychain nor network (`GIT_ALLOW_PROTOCOL=file`). Only `push`, `fetch`, `ls-remote` as the
    first argument, or after `-C <root>` where the root is the project or one of its folders (the queue's
    `git -C <repo> push --force-with-lease=…` and `ls-remote --refs`), run in a nono intercept sandbox with Keychain read and
    network: `GIT_ALLOW_PROTOCOL=https`, editors `:`, the caller's `GIT_*` dropped, and nono prepends `--no-pager -c
    core.hooksPath=/dev/null -c core.fsmonitor=false -c core.askPass= -c core.alternateRefsCommand=exit 0 -c
    credential.helper= -c credential.https://github.com.helper=osxkeychain -c gpg.format=openpgp -c gpg.program=gpg`. Any other shape (`-c`,
    `--config-env`, `--git-dir`, `--work-tree`, `--exec-path`, `--no-pager`, an alias, another or relative `-C` path) runs
    in the local sandbox, so its network fails with `transport 'https' not allowed`. `clone` gets network without the
    Keychain (its own `--config` can install filters): a private clone is `git init`, `git remote add`, `git fetch`,
    `git checkout`. `pull` (merge drivers and filters from the repository config would run with the Keychain) and
    `credential` are refused by nono with a text that names the route (`git fetch`, then `git merge --ff-only` or
    `git rebase`).
  - Environment: the local sandbox passes `PATH HOME USER LOGNAME LANG LC_* TERM TMPDIR SSL_CERT_FILE` and
    `GIT_AUTHOR_*`, `GIT_COMMITTER_*` (name, email, date), `GIT_INDEX_FILE`, `GIT_DIR`, `GIT_WORK_TREE`, `GIT_EDITOR`,
    `GIT_SEQUENCE_EDITOR`, `GIT_MERGE_AUTOEDIT`, `GIT_OPTIONAL_LOCKS`; the Keychain sandbox only the plain list. Never
    passed: `GIT_CONFIG_*`, `GIT_SSH*`, `GIT_ASKPASS`, `SSH_ASKPASS`, `GIT_PROXY_COMMAND`, `GIT_EXTERNAL_DIFF`, `GIT_PAGER`,
    `GIT_EXEC_PATH`, `GIT_TEMPLATE_DIR`, `XDG_CONFIG_HOME`. Both force `GIT_TERMINAL_PROMPT=0`, `GIT_PAGER=cat`, `PAGER=cat`
    and `HOME` (the real home), so non-interactive `git log`/`diff`/`show`/`grep` never fail trying to exec `less` (the
    `ExternalBoundaryGitNarrowingOff` rollback also forces `GIT_PAGER=cat` and `PAGER=cat` via `set_vars`, while caller
    `GIT_PAGER` stays excluded from `gitLocalEnvironment`), and the user's `~/.gitconfig` (identity, LFS filters,
    `http.postbuffer`) and Homebrew's system config (the `osxkeychain` helper) stay effective and cannot be replaced;
    `GIT_CONFIG_GLOBAL`/`NOSYSTEM` are not set.
    `GIT_EDITOR=true` and `false` now run in the local sandbox (exec of those two files allowed); `:` works everywhere.
  - `project_diagnostics` composite operations (2026-12-19, channel 3; `ChatDirectoryRuntime/server.py`, `AgentAutonomy.swift`):
    `operation` now accepts `preflight` (`load` + `heavy_tasks`) and `all` (`load` + `heavy_tasks` + `app`) alongside the
    unchanged `load`, `heavy_tasks` and `app`, keeping `additionalProperties: False` and no paths or commands. Composite
    responses return `complete: true|false`, isolate per-section failures (e.g. `ps` timeout leaves `load` intact with
    `complete: false`), sort `heavy_tasks` by severity (`xcodebuild` > `swift-task` > `swift` > `swiftc` > `performance-probe`),
    include `total`/`omitted`, and cap serialized UTF-8 output at `<= 8 000` bytes. Shared RU/EN `AgentAutonomy` guidance
    (Claude, Codex, Antigravity) recommends one `preflight` call and re-checking any section when `complete: false`.
    Antigravity also receives typed RU/EN `switchboard_chats` (`<= 1 800` chars) and `switchboard_mail` (`<= 600` chars,
    strictly gated by `AgentMailGrant.allowWrites`) cheat sheets (`AntigravityToolGuidance.swift`) derived from the exact
    attached server arguments so it can call lazy MCP tools without reading `*.json` schemas.
  - gh: Keychain and network as before, argument allow-list (default deny): `pr`, `issue`, `repo`, `api`, `run`,
    `workflow`, `release`, `search`, `label`, `status`, `cache`, help and version, exact `auth status` (`--active`,
    `--hostname github.com`); refused with a reason: `auth token`, `--show-token`, `auth git-credential`, `extension`,
    `ext`, `alias`, `config set`; extensions and aliases run by name fall to the default deny. No `GH_*`/`GIT_*` from the
    caller (`GH_HOST`, `GH_CONFIG_DIR`, `GH_TOKEN`, `GH_ENTERPRISE_TOKEN` would redirect host, config or token); forced
    `GH_PROMPT_DISABLED=1`, `GH_NO_UPDATE_NOTIFIER=1`, `GH_PAGER=cat`, `HOME`.
  - Both providers (same planner input). Plan authority carries the sandboxes, routes, refusal forms and prepended
    arguments, so a change replaces the process (Claude: launch identity; Codex: next worker).
  - Rollback: `defaults write local.daniil.switchboard ExternalBoundaryGitNarrowingOff -bool YES` gives git and gh the
    previous policy from the next planned process of a chat (Claude: next turn, the authority changes; Codex: the next
    new worker). Delete the key to return.
  - Verified: the emitted document with the pinned helper (`nono profile validate`, unit test
    `narrowedGitPolicyIsAcceptedByThePinnedHelper` when `.build/nono/nono` exists): Keychain only in the intercepts;
    `nono why` for the refusals and, with each route's matchers replayed as an allow-list (`why` does not report
    intercepts), for the accepted and refused shapes. Not verified live: that an intercept sandbox really replaces the
    selection at run time and that `argv_prepend` reaches git, a real push with the neutral environment, LFS. The probes
    (`probe-nono-runtime.py`, `probe-codex-nono.py`) have the checks but were not run.
  - Remains: inside the Keychain sandbox `/bin/sh` must run (git runs every credential helper through the shell), so
    anything the prepended config does not cover could still run there; known uncovered: none for `push`/`fetch`/
    `ls-remote` over https. The remote URL, `url.*.insteadOf`, `http.*.proxy` and `http.*.sslVerify` are
    repository-controlled (URL-scoped `http.*` keys beat a command-line value). Host pinning (2026-11-13, user decision;
    `ExternalSandboxPlanner.gitCredentialHost`): the only helper is `credential.https://github.com.helper=osxkeychain`,
    so git asks it only when the credential's protocol and host are `https://github.com` (the final URL after
    `insteadOf`, and a proxy URL with a user name); no stored password of another site can be requested. The host is a
    constant, not read from `.git/config` (agent-writable) and not a project setting: a remote on another host gets no
    password under the boundary (`could not read Username`, prompts are off). Accepted residual (user decision
    2026-11-13: not needed, no follow-up task): with a local proxy and TLS verification off, or with verification on
    through the repository-settable `http.sslCAInfo`, `http.proxySSLCAInfo` or `http.curloptResolve`, an agent could
    still capture the `github.com` credential itself; closing it would need `network.allow_domain` on the intercept
    sandbox, which needs nono's session proxy for all agent traffic. Unit-tested; not checked live (probe check
    `developer/git-foreign-host-no-helper` exists, the probe runs only outside a sandbox). gh: `gh api`/`release upload` can upload any file gh reads, the Keychain database
    file included (encrypted); a proxy credential for gh is the later fix. LFS objects are not uploaded on push (the
    pre-push hook is off; `git-lfs` could not run in the mediated sandbox before either). `git -C <path>/ push`, a
    relative `-C`, `git remote update`, `git submodule update` and local `git fetch ../repo` (file transport) have no
    network or fail.

- Pipes between two mediated commands hang (nono 0.81.0 defect, found 2026-11-21). A Claude chat's
  `git show HEAD:PERMISSIONS.md | awk … | git hash-object -w --stdin` hung for over 30 minutes with no output; the
  file form `git hash-object -w --path P FILE` returned at once.
  - Cause, proven: the shim sends its stdio to the supervisor (`tool-sandbox/protocol.rs` `recv_stdio_fds`), which
    receives them with `recvmsg(…, 0)` and never sets `FD_CLOEXEC` (`crates/nono/src/supervisor/socket.rs`
    `recv_fd_via_socket`; macOS has no `MSG_CMSG_CLOEXEC`). `platform/macos.rs` `launch_child` then forks every mediated
    child with `std::process::Command`, which closes nothing else. So every mediated child inherits the stdio of each
    other mediated call in flight. Reproduced with the pinned helper outside any sandbox: the real `git apply --check`
    of `git show :f | git apply --check` held fd 16, the write end of its own stdin pipe (`lsof`), and never saw EOF.
    `wc -c | wc -l` hangs the same way, so it is not git-specific. v0.82.0 has the same code. No policy field controls
    it. `resources.wall_time_seconds` would also kill long `fetch` and `push` runs.
  - What works: a mediated writer into a plain reader (`git show … | cat`), a plain writer into a mediated reader
    (`printf … | git …`, a heredoc into `git commit -F -`, `< file`), command substitution, files. Concurrent
    mediated calls are not serialized. What hangs: any mediated reader whose input comes, directly or through plain
    stages (`awk`), from a mediated writer in the same pipeline: `git diff | git apply`, `git show | git hash-object
    --stdin`, `git format-patch --stdout | git am`, and the same with `gh` or `security`. The real child is started in
    its own session and survives the chat's kill; `ps` cannot show it under the boundary.
  - Mitigation, channel 2, both providers (shared planner, only with the git narrowing on): the existing git
    invocation policy refuses the prefixes `hash-object --stdin` and `hash-object -w --stdin`, bare or after `-C <root>`,
    before git starts. The RU/EN text names the cause and the file route (`git hash-object -w --path <path> <file>`).
    This also refuses the working plain-writer form of those two prefixes. nono's argv matchers cannot see where stdin
    comes from, and `apply`, `am`, `commit -F -`, `update-index --index-info`, `cat-file --batch` stay allowed, because
    a heredoc or file feeds them correctly. They still hang when a mediated command feeds them. `--path P --stdin` is
    not matched. No grant, route, approval, ledger reason or decision changes.
  - Not done: a Claude hook refusal for pipelines that join two mediated commands (Codex has no hook, invariant 14),
    and an upstream report to nono. Verified: unit tests (`mediatedGitRefusesHashObjectStdinAndKeepsFileOperands`,
    `nono why` with the pinned helper), the probe `scripts/probe-nono-runtime.py --nono .build/nono/nono
    --git-stdin-only` outside any sandbox (refusal exit 126 with the text, file route, plain pipe returns, and
    `git/nono-mediated-pipe-leak-still-present`, which fails once a fixed helper stops the hang). Checked live 2026-11-21
    (isostudio, Claude chat 32CBECA8, build 565): `printf x | git hash-object --stdin` refused at once with exit 126 and the
    text; in the same chat `/usr/bin/security list-keychains` was refused by the hook (`denyList`), the listed item read
    `security find-generic-password -s isostudio-sentry -a auth-token -w | wc -c` ran, Read opened `.env.example` and
    refused `.env`.

- `scripts/build-app.sh` and the queue's `confirm-live` read the process list and a process's path and
  start time through libproc instead of `ps` (2026-11-12): `ps` stopped the app build after a
  successful compile under the boundary. libproc sees every process there.
- Mediated `git` (2026-11-12): `/usr/bin/git` is Apple's `xcrun` shim and cannot start inside a
  mediated sandbox (`couldn't stat Xcode's Info.plist`; seen live in this project, where every git
  command failed under the boundary). The planner now mediates the real binary (`resolveGit`:
  Homebrew's git, else `xcrun --find git`). Checked live with Homebrew's git; the `xcrun` branch
  is covered by a unit test only.
- A checkout behind `origin/main` still has the old `scripts/verify-project.py` and
  `scripts/build-app.sh`: from a chat under the boundary they fail on `ps` until the checkout is
  updated (run the queue script of an updated worktree with `--repo` and `--state-dir`).
- The queue holds an install lease: while an installed batch still waits for `confirm-live` or
  `publish`, `install` of another batch is refused, unless the lease is older than 45 minutes or
  the user approves `install BATCH --take-over` (see `scripts/verification-README.md`).
- Mediated `git` cannot exec helpers outside its trees (`/bin`, git-core, and since 2026-11-13 `/usr/bin/true` and
  `/usr/bin/false` in its local sandbox): `GIT_SEQUENCE_EDITOR=sed …` fails; `GIT_EDITOR=:` (git's built-in no-op) and
  `true` work. With the rollback switch on, `true` fails again.
- Process-fixture tests (`ClaudeInteractiveTests`) were flaky when run from a chat under the external boundary
  (2026-11-13, queue logs `1297d1b3`, `f948a195`, `c24b35de`). The earlier note blamed the SwiftUI layout suite
  `SettingsProposalLayoutTests` for doubling their wall time; that was wrong: the same suites take 8-9 s with or
  without it under the boundary and about 4.3 s outside any sandbox, so the slowdown comes from the boundary
  (process start and file I/O; its cause is not investigated). The failures had two separate causes:
  - Read races, seen with and without the layout suite: `claudeDeveloperWritesIntoASharedFolderWithoutAsking`
    decoded `home/answer` once the file existed, while the fixture was still writing it. Fixed in the tests: the
    fixtures replace whole-document files through a temporary file and `os.replace`, append log lines with one
    `os.write` on an `O_APPEND` descriptor, record a launch before their first frame, and the test waits until the
    answer decodes. Every other fixture file a test reads is written before the frame the test waits for. With
    `SWITCHBOARD_FIXTURE_DELAY_MS` (tests only: each fixture write and frame waits that long) the four process-fixture
    suites pass at 150 ms and 250 ms (about 2x and 2.7x their wall time); the old read fails every time at 150 ms.
  - Extra launches (`claudeDeveloperRoleRegistersTheCommandHookAndAnswersByRole`,
    `claudeBoundaryHandsTheTokenOnlyOnFd3AndAnswersByTheBoundary`, and locally `claudeIdleBackgroundCliIsReleased`),
    seen only in runs that included `SettingsProposalLayoutTests`. Not slowness: that suite switched the process-wide
    app language (`L10n.use`) while it rendered, the Claude system prompt is localized and part of the launch identity,
    so a turn submitted in that window replaced the warm process. The app itself never switches language in a running
    Mac process, so this was a test interference, not a product race. Fixed in the tests: `SettingsProposalBoundarySummary`
    takes an optional `language` (default: the process language) and the layout suite renders both languages through
    it; `noTestSwitchesTheProcessLanguage` fails when a test file calls `L10n.use(` again (allowed list empty).
    `ClaudeInteractiveTests` with the layout suite then passed 7 of 7 local runs. A separate `native-tests` check
    would not have isolated the suites anyway: the verification queue merges all `native-tests` filters of one task
    into a single run. The two exact-count assertions print the launches (the boundary one with each prompt's start).
- A task submitted from the CLI sandbox cannot be run from a chat under the boundary (`toolchain changed since
  submission`): the environment fingerprint differs. Submit and run from the same mode.
- Narrowed git and gh, live 2026-11-13 (Claude chat 4942F27A, build 508): local git keeps the user's identity
  (author name and email equal the global config), `GIT_EDITOR=true` and `:` work, an alias gets no Keychain, `GIT_CONFIG_COUNT`
  injection is ignored; `fetch`, `-C <project> ls-remote --refs` and `push --dry-run` work; `pull` and `credential` are
  refused with the route text; `-c ... push` is routed to the local sandbox (`transport 'https' not allowed`); the queue
  published this change itself (push with a lease) under the narrowed git. Not checked live: Codex, `clone`, the probes,
  the rollback switch.
- `gh` under the boundary (fixed 2026-11-13, user decision; `ExternalSandboxPlanner.ghLoginReads`, `chainGitHub`). Before,
  repository commands failed: `gh pr checks` started git and nono refused the chain (`tool 'gh' is not allowed to invoke
  git`), and gh found no login: `~/.config/gh` was not readable in its sandbox, and its keyring lookup (go-keyring starts
  `/usr/bin/security find-generic-password -s gh:github.com` by absolute path) is refused in every project, because
  nono's child exec gate (`add_child_process_exec_gate_with_policy`, `tool-sandbox/platform/macos.rs`) lets gh's sandbox
  start only gh itself and the shims; seen as HTTP 401 with the account read. Seen live in Codex chats 2849861C (hw-bench,
  git chain) and 92CF9E1E (nextjs-sanity-platform: no `github` access set, so gh ran unmediated without its login; the
  route there is a proposal with `addPresets: ["github"]`). Now:
  - The `github` access set no longer lists `~/.config/gh` as a session read (it did until 2026-11-13, so every command
    of such a project, `cat` included, could read gh's login record against invariant 12; on the native paths gh runs
    as a trusted command outside the sandbox and never needed it).
  - gh's sandbox alone reads `~/.config/gh`, read-only, when `hosts.yml` has no plain-text `oauth_token` value; with a
    plain token (`--insecure-storage`) nothing is granted, because `gh api` can upload any file gh reads. A linked folder is
    not followed. Part of the authority (`reads=`), so a change replaces the process.
  - In the narrowed mode only: gh `can_use` git; git's `from.gh` edge is a copy of its session edge (local sandbox, the same refusals; the intercepts
    give push/fetch/ls-remote the same Keychain route as the agent's own call). A chained call never gains a right the
    agent's direct call lacks.
  - gh's sandbox may start `/usr/bin/security` (one Seatbelt `process-exec` rule through `executableFiles`, emitted in
    `unsafe_macos_seatbelt_rules`, which lifts the child exec gate for that file only). An intermediate attempt
    (`allow_direct_exec_bypass` on `security`, 2026-11-13) did not help and was removed: that field only affects the
    session's outer exec gate (`add_outer_process_exec_gate`), not a command sandbox's children; the earlier note that a
    start by absolute path runs in the caller's sandbox was wrong.
  - Residual risk: gh's sandbox holds Keychain read and may now run `security` with any arguments. gh itself starts it
    only for its own item, and the agent cannot make gh run another program (extensions and aliases refused, no `GH_*`
    passed), but any code path that runs inside gh's sandbox could read other Keychain items. Before the narrowing gh had
    the same Keychain grant; a proxy credential would remove it but needs nono's CA in the user trust store for Go
    (`macos_trust.rs`; user decision 2026-11-13: not now).
  - Verified: unit tests and `nono profile validate`/`nono why --caller gh` with the pinned helper. Live: see
    `docs/improvements.md`. `gh auth token` and `gh extension` stay refused; `gh -R owner/repo …` with `-R` first stays
    denied by the argument allow-list (put `-R` after the subcommand).
- Settings proposal files in a chat's own folder that do not decode or change nothing are still removed, but the app
  now queues one fixed continuation to that chat (`SettingsProposalOutcome.unusable`, RU/EN, with the format, at most one
  per chat in ten minutes). Before (until 2026-11-13) they vanished unseen and the chat believed its request waited.
- Codex commands bypassed the mediation shims (found live 2026-11-13, Codex chat D12755A8, arena-hw-bench, build 508).
  Codex 0.167.0 runs shell commands as `zsh -lc` (codex-rs/core/src/shell.rs `derive_exec_args`, login on by default),
  and its shell snapshot is also taken in a login shell and applied only to `-lc` commands
  (core/src/tools/runtimes/mod.rs `maybe_wrap_shell_lc_with_snapshot`). A login zsh reads `/etc/zprofile`, whose
  `path_helper -s` puts the `/etc/paths` folders first, so `/usr/bin/git` came before nono's shim folder and mediated
  `git`, `gh`, `pgrep`, `security` ran unmediated, without the Keychain (private https fetch failed). Claude chats under
  the boundary showed the shim folder first (nono prepends it to the PATH it passes on). Fix
  (`CodexConnection.boundaryArguments`, `boundaryEnvironment`): under the boundary the app-server gets
  `-c allow_login_shell=false` (core/config.schema.json: login requests are rejected and an omitted `login` means a
  non-login shell; the snapshot warm-up is skipped, core/src/unified_exec/shell_snapshot.rs), so commands run as
  `zsh -c` with the PATH nono passed on, shims first. The provider's PATH under the boundary is Claude's base list
  (`/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`) followed by the app's other inherited absolute
  entries, once each. PATH is lookup order only; no right changes. Side effect: Codex commands under the boundary no
  longer read the user's login profile, so PATH additions from `.zprofile` and `.zshrc` are absent (`.zshenv` is still
  read). The native path is unchanged. A worker started before the update keeps the old arguments until it is replaced.
  Checked live 2026-11-13 (same Codex chat D12755A8, build 513): `which -a git` prints the nono `shims/git` first,
  `git ls-remote --heads origin` on the private https repository returns 2 heads, mediated `pgrep -lf Switchboard` sees
  processes outside the sandbox. Not checked live: `gh` and `security` in Codex, Keychain items in Codex, Homebrew tools
  on the new base PATH.
- Under nono `ps` cannot run (setuid) and `log show` cannot run in any sandbox: use
  `project_diagnostics` and `app_log`. `pgrep` sees only sandboxed processes unless mediated.
  `lsof -i` and `sysctl -n vm.loadavg` work.
- `app_log` and `request_app_restart` reach chats whose project contains the running app bundle, and since 2026-12-10
  also chats in a linked git worktree of that repository (e.g. `.claude/worktrees/*`), verified bidirectionally in both
  `ChatDirectory.hostApplication` and `ChatDirectoryRuntime/server.py` (`<project>/.git` -> `<main>/.git/worktrees/<name>`
  and `<main>/.git/worktrees/<name>/gitdir` -> `<project>/.git`). Unrelated projects cannot forge this back-pointer.
- A new Codex thread has no thread ID when its diagnostics server starts, so its restart request
  restarts the app but continues nothing; after the thread is resumed (its next server start) it
  carries the ID.
- `scripts/request-app-restart.sh`, `scripts/prepare-nono.py` (needs the certificate chain; run it
  outside a sandbox) and so `scripts/build-app.sh` as a whole are unverified under the boundary.
- job-search's trusted `launchctl` and `cp … ~/Library/LaunchAgents/` keep its Claude chats on the
  CLI sandbox (inventory); no app-owned tool covers them.
- The command inventory (`ExternalSandboxPlanner.unrunnableTrustedCommand`) and mediated `pgrep` apply
  to both providers through the same planner inputs (Codex since 2026-11-12, after the user removed
  this project's trusted `/usr/bin/log show`). The base entries `ps` and `sysctl -n` are exempt for
  both. Not checked live for Codex: a project with an unrunnable trusted command and its notice
  (`pgrep` is checked).
- The Codex fallback notice appears when a worker starts (new chat, scope change), not on every
  turn: a chat whose worker is kept shows it once. Claude shows a notice for "command sandbox off";
  Codex treats it as role-defined and only logs it, as the brief of 2026-11-12 asked.
- Legacy Claude in Chrome (`--chrome`, `mcp__claude-in-chrome__*`, `ClaudeBoundaryFallback.userChrome`,
  `ClaudeIntegration.boundaryCandidate`, `userChromeInstructions`) was removed on 2026-12-19 (Wave 4A-1).
  All Claude chats with the My Chrome add-on (under the external boundary behind the relay, and outside
  the boundary directly) now use the app-owned `switchboard_user_chrome` server (channel 3, the same
  extension and grant model as Codex and Antigravity). Without a grant from the Switchboard Chrome
  extension, the chat stays under the external boundary without user Chrome tools rather than falling
  back to the CLI sandbox. A grant's capability rotates after an hour without a send; the changed launch
  then replaces the process at the next turn, also one kept for background tasks.
- Access requests: eligible cards reach the mobile app (pending live verification); all target
  projects must be shared. A proposal without a known author (a root
  file without a valid `chat`, a folder of no current chat: unknown, archived, a scheduled run, an
  unmapped Codex token) keeps the global sheet, says so, and continues nothing. A running turn is
  not interrupted: the new rights apply from the next turn.
- Per-chat proposal folders (2026-11-12): the author comes from the folder the app chose at launch,
  never from the agent (defect: Codex chat 65037D41 wrote no `chat`, so Apply continued nothing).
  An existing chat gets its folder at its next process launch (Claude: the grant is part of the
  launch identity, so the first turn after the update replaces the process once; Codex: the next
  new worker). Until then a process started before the change still holds the whole inbox and
  could write into another chat's folder. Review ids are `<name>.json` or `<folder>/<name>.json`;
  `remove` refuses `..`, deeper paths, hidden names and linked folders. Empty folders of no chat
  are removed after an hour. A Codex token folder whose map entry is lost (the map write failed)
  is treated as unknown. Not checked live.
- Refusal texts without the route: Claude `outsideRoots` on the CLI-sandbox path, `network` (role
  without network, in `permission()` and the hook), `connectorScope`, `turnEnded`,
  `unsupportedTool`, `notOwnSubagent`. Codex: the app answers approvals with protocol decisions
  (`decline`, `cancel`) that carry no text, and an engine refusal under `approvalPolicy: never`
  has no app text. A nono OS refusal carries no text for either provider. These paths are covered
  only by the `AgentAutonomy` rule. ACP (Antigravity) refusals are unchanged.
- `addCommands` under the boundary (2026-11-12, defect: psy-wiki Claude chat 9D550E53 applied a trusted
  `scripts/transcribe-audio` that reads the Keychain; nothing changed and the chat retried). The review (card and
  sheet) now plans the requesting chat's provider and role (unknown author: every provider, project default role) for
  the project as it would be after the proposal, with the adapters' planner inputs (`SettingsProposalBoundary`,
  `AgentIntegrationFactory.proposalBoundaryKind`). Per added command it says either "runs inside, no extra access"
  (naming an access set whose mediated command would cover it; else an app-owned tool, a folder, a Keychain item; for a
  `security` command always a Keychain item, `addKeychainItems`) or "the boundary cannot run it: the chats move to the
  provider's sandbox with prompts". Apply stays enabled.
  When everything the proposal adds is such a no-effect command, the continuation is the fixed `appliedWithoutEffect`
  text (do not retry; report the blocker or request the right access). Not checked live; the Claude token and Codex
  launch-info preconditions are not part of the review.
- Project skills (2026-11-12, `ProjectSkills`): the app's link folder `project-skills/<project key>` in its data
  directory (outside every provider home and project) is a read grant for both providers: Claude through
  `sandboxReads` (CLI sandbox and the boundary's `extraReads`), Codex through the worker's `workflowDirectories`.
  Each link points at a skill folder inside the project, which the chat already reads; skills whose folder,
  `SKILL.md` or any inner link resolve outside the project, or whose front matter has keys beyond
  `ProjectSkills.descriptiveKeys` (`allowed-tools`, `hooks`, `model`, ...), are not linked. The user's own
  `~/.claude/skills` have no such front matter filter. Checked live 2026-11-13: Claude lists and launches
  `project:<name>` (psy-wiki `.claude/skills`, this project's `.agents/skills`), Codex lists the same skills by bare
  name, no duplicates. Not checked live: a skill excluded for its front matter, a link out of the project.
- Grant provenance (2026-12-10, `GrantOrigin`, `Project.grantOrigins`): project grants added via settings proposals
  (`SavedState.apply`) or Project Settings (`DeskModel.updateProjectRoles`) record `addedAt`, `source` (`proposal`/`settings`),
  optional `chatID` and `reason` (metadata only; never grants rights, invariant 1), pruned on removal, shown in Project Settings
  and included in `.agents/skills/access-review/scripts/access_requests.py`. `access_requests.py` also flags unused extra
  folders, custom trusted commands and named Keychain items with zero non-denied ledger records in the review window
  (`unusedGrants` + markdown section, with provenance when recorded).
- Teardown (2026-12-10, `ProcessGroupTerminator`): before signalling, snapshots both the worker's process group and any
  descendant PIDs that moved into separate process groups (e.g. Claude background Bash tasks), signalling both on `SIGTERM`
  and verifying process start times before `SIGKILL` to prevent PID-reuse races. Live re-run of `probe-claude-nono.py`
  check 6 outside any sandbox remains pending.
- Network proxy (`nono` `network.allow_domain`, 2026-12-10, `AllowedDomainRule`, `Project.allowedDomains`, `ExternalSandboxPlanner.Input.modelDomains`):
  - Channel 1 (no TLS interception, no CA installed in the user Keychain; plain CONNECT tunnels verified with `nono 0.81.0` `profile validate` and `nono why --host`).
  - Roles without network (`Editor`): eligible for the external boundary whenever the adapter supplies its `modelDomains` (Claude: `api.anthropic.com`; Codex: `api.openai.com`, `chatgpt.com`, `auth.openai.com`; Antigravity: `*.googleapis.com`). They receive ONLY `modelDomains` and ignore `Project.allowedDomains`. Adapters without `modelDomains` fail closed to `.networkOff`.
  - Roles with network (`Developer`, `Routine operator`): `Project.allowedDomains` (set only by the user in Project Settings → Command sandbox, empty by default) restricts outbound network under `nono` to `modelDomains + allowedDomains`. When active, mediated `git`'s Keychain intercept sandbox also pins its network to `allow_domain: ["github.com"]` instead of `allow_all: true`. Changing `allowedDomains` changes `plan.authority` and replaces the worker process on the next turn (invariant 10).
  - Proxy credential injection (2026-12-10, user decision, `ProxyCredentialRule`, `Project.proxyCredentials`): projects can declare network-layer proxy credentials (`name`, HTTPS `upstream`, `keychainService`/`keychainAccount` checked against `KeychainItemRule.reserved`, `envVar`, optional `injectHeader`/`credentialFormat`) in Project Settings → Command sandbox. Under `nono 0.83.0` (`NonoRuntime/runtime.lock.json` upgraded from `0.81.0` to `0.83.0`, SHA-256 and vendor signature verified), `ExternalSandboxPlan` emits `network.credentials` + `network.custom_credentials` with `keyring://<service>[/<account>]` and passes `--trust-proxy-ca` only when a project configures proxy credentials. The sandbox receives only a phantom token in `envVar`; the real Keychain secret stays in `nono`'s host-side proxy and is injected only on HTTPS requests to `upstream`. Never reaches Reader or Editor. Changing proxy credentials changes `plan.authority` and replaces the worker process (invariant 10).
- `git worktree add ../sibling` is outside the git grant.
- Requests outside an active turn (background sub-agents) get the role's own answer; what would
  need the user is refused.

### Native push signing key (2026-11-13)

`Switchboard.APNs` is a reserved Keychain service prefix for both providers. Project
settings cannot grant its items to agents. The Mac app reads/writes the signing key
itself through Security.framework (`Switchboard.APNs.v1`, account `auth-key`); agents
never receive the PEM or JWT. No new role, broker grant or app-owned agent tool is added.
This uses ordinary application storage, not a new agent permission channel. Source
and tests run inside the existing boundary (channel 1). The fixed app-owned iPhone
installer (channel 3) keeps its existing signature/team/bundle checks and no-retry rule.
No permission invariant or taken decision changes. PostgreSQL database tests remain
blocked inside the external boundary by its shared-memory refusal (the user ran the suite successfully in Terminal); a trusted Python command
would not remove that boundary and is not a valid workaround.

### Docker daemon socket (2026-11-20, live check pending)

Found: a chat of `sportradar-engineering-exercise` got `~/.docker` as a writable folder, yet
`docker version` still failed with "permission denied" on `/var/run/docker.sock` (a link to
`~/.docker/run/docker.sock`). nono 0.81.0 has the required group `deny_credentials` (`~/.docker`,
`~/.ssh`, `~/.aws`, `~/.kube`, `~/.npmrc`, ...); `--allow` does not lift it, only
`--bypass-protection <path>` does (`nono run -v --dry-run`).

User decision: a `docker` access set, ticked on purpose (no markers). Channel 1 (inside the
boundary), compiled from the project settings (invariant 1). `AccessPreset.unixSockets` reaches
`CommandSandbox.unixSockets`; the planner resolves each existing socket (the link target) and passes
`--allow-unix-socket <socket>`, plus `--bypass-protection <socket>` when the socket lies under a
`protectedPaths` entry. Claude's native sandbox gets `network.allowUnixSockets` and a read grant of the
socket file (both the given path and its target). Under the boundary `DOCKER_CONFIG` points to an empty
folder in the worker's temp grant: Testcontainers (`auth/get-auth-config.ts`) sees `~/.docker/config.json`
and fails with EPERM reading it; registry sign-ins therefore stay unavailable to agents. Known gap: Claude's
native sandbox does not set `DOCKER_CONFIG`. Codex native `workspaceWrite` with network already
allowed the socket; no change there. Risk accepted by the user: the daemon can start a container that
mounts any shared host folder, so this set reaches beyond the project roots.

Diagnostics: a saved folder grant under `protectedPaths` is reported in the chat on launch by both
providers (`ExternalSandboxPlan.protectedFolders`, `foldersNotice()`), and the agents' proposal rule
says such folders stay closed and names the `docker` set. `protectedHomePaths` copies nono 0.81.0's
`deny_credentials` and `deny_keychains_macos`; update it when nono is upgraded.

### Missing explicit folders (2026-11-15, implementation pending verification)

Channel 1 fixes compilation of existing grants, without changing an invariant or taken decision.
A saved explicit folder that does not exist remains omitted from nono, never replaced by its
parent and never created by the planner. Both providers diagnose these exact omitted roots in
the chat on launch. These diagnostics are UI events, not model context. Optional absent preset
paths stay quiet. Existing proposal review (Mac and phone) warns before Apply, and its fixed
continuation distinguishes saved access from effective access. Duplicate proposals keep the
existing `alreadyGranted` outcome; shared RU/EN instructions explain the distinction and forbid
repeated proposals, parent grants as a workaround and uncertain action replay.

Codex now recomputes the existing plan at each prepare/submit and includes `plan.authority`
in its existing dedicated-worker scope. Claude already compares that authority each turn.
A filesystem change that changes compiled grants replaces the worker on the next message,
including its background descendants; it does not hot-patch a running process or retry a turn.
Codex keeps a new thread's original token inbox while comparing plans, so the first subsequent
message alone does not change authority. Replacement releases the old thread writer, stops the
old worker tree before resuming the new worker, and clears a failed replacement's scope.
No filesystem watcher, new policy layer, app-owned tool, fallback or additional grant is added.
Live checks and required sandbox probes remain pending; see `docs/improvements.md`.

## 6. How to fix a defect in this area

1. **Capture the real failure first.** `inspect_chat` or `zsh scripts/chat-lookup.sh <ID>` for the
   chat; the ledger row and its `reason`; the exact error text. Classify it:
   - a prompt was shown (`asked`, `hookAsked`);
   - the app refused (`denied`, `hookDenied`, `unsupportedTool`);
   - the OS refused inside a sandbox (`Operation not permitted`, exit 1 with no ledger row);
   - the fallback path ran (log category `externalSandbox`).
   Do not write code from a guess about which one it was. Read the installed provider version's
   contract, not a summary of it.
2. **Name the operation, then its channel** (section 1):
   - ordinary project work that the user already granted → channel 1: fix how the grant is compiled
     (`ExternalSandboxPlanner`, `Project.commandSandbox`, `ClaudeLaunchPolicy`), for both providers;
   - needs the Keychain or a credential → channel 2: a mediated command tied to an access set;
   - reads or changes app or host state → channel 3: a narrow app-owned tool, shared by both
     providers;
   - the user never granted it → channel 4: a readable refusal and a settings proposal. No code
     change grants it;
   - on a deny list → it stays denied; improve the reason text if the agent could not act on it.
3. **Check the invariants** in section 3 and the decisions in section 4. If the fix needs one of
   them changed, stop and ask the user with the concrete case.
4. **Keep the fix as small as the defect.** One shape in `AgentCommandPolicy`, one grant in the
   planner, one tool. No second policy layer, no new permission vocabulary.
5. **Verify** (section 8), then update section 5 if the state or a known gap changed.

Wrong fixes that were proposed or shipped before, and why:

| Wrong fix | Why it is wrong | Right direction |
| --- | --- | --- |
| Add `ps` to the trusted commands | A trusted command does not pass the external boundary; `ps` cannot run there at all | Channel 3: diagnostics tool |
| Run the whole verification queue outside the boundary | The queue runs project scripts the agent can edit: a sandbox escape named "build" | Only load and process facts move to channel 3 |
| Put a nono policy on `/bin/zsh` to give the shell cache rights | A shell is not an authority carrier; nono denies its direct exec | Session union for paths, mediation for Keychain commands |
| Guess from command text whether the CLI sandboxes it (`runsSandboxed`) | Wrong in both directions: false prompts and one unsandboxed command allowed | The CLI's own flag |
| Answer approval callbacks automatically after "observing" a match | Observation is audit, not authority | Remove the prompt by establishing the boundary |
| Add project folders to Codex writable roots for a cache | File tools get the same write | Access-set path in the session union, recorded as an approximation |
| Pass the Claude token in an environment variable | Agent Bash reads it through `sysctl KERN_PROCARGS2` | fd 3 through the launcher |
| Tests built from the adapter's own constants | They pass while the real provider message differs | A fixture copied from a sanitized real message |

## 7. Grant review

Every answered request widens a project for good, so the settings are reviewed on a schedule
(target: twice a week) with the `access-review` skill. The review only proposes; the user applies.

- **Remove:** a grant no chat used in the review window; a grant wider than its use (a folder where
  one subfolder is used, writable where only reads happen, a command prefix that also matches a
  destructive form); anything from the skill's "do not grant" list that got in.
- **Narrow:** replace single commands and folders with an access set when one covers them.
- **Promote:** the same safe grant in several projects becomes a default, so it stops being asked.
- **Report:** refusals followed by a retry of the same command (`denied_then_retried`) and long
  turns after a refusal. They show a missing default, a missing app-owned tool or an agent that
  ignored "After a refusal".

Keychain items are listed per project in every review: each is a standing secret grant. An item no
script reads any more is removed.

Removals go out as settings proposals (`removePresets`, `removeFolders`, `removeCommands`,
`removeKeychainItems`), one rule
per file, and are recorded in `docs/access-reviews.md`.

## 8. Verification

- Tests: `zsh scripts/test.sh --filter` with the files that cover the change. The set for this area:
  `AgentRoleTests`, `AgentCommandPolicyTests`, `CommandSandboxTests`, `ExternalSandboxTests`,
  `ClaudeInteractiveTests`, `CodexWorkerIsolationTests`, `AgentPermissionSupportTests`,
  `SettingsProposalTests`, `CapabilityLedgerAuditTests`, `RoleAddOnTests`. Every new allowed shape
  gets negative tests beside it.
- Boundary changes: run `ExternalSandboxTests`, `python3 -B scripts/test-prepare-nono.py`, and live
  checks in the running app (one-off November probes `probe-*-nono.py` and `nono_git_policy.py`
  were retired in Wave 7B-3 after coverage moved into `ExternalSandboxTests.swift`).
- Skill script: `python3 scripts/test-access-review.py` when the ledger schema, decision values or
  access sets change.
- Live, in the running app, for both providers: a new Developer chat and a resumed one perform the
  fixed operation with zero prompts; one action outside the boundary is refused with the reason;
  the ledger rows carry the expected `reason`.
- Record the result in `docs/improvements.md`. State what was not checked.

## 9. Code map

| Area | Files |
| --- | --- |
| Profile and support declarations | `Sources/AgentContract/AgentPermissions.swift` |
| Roles, add-ons, resolution per chat | `Sources/ContextCore/AgentRoles.swift`, `Sources/ContextDesk/DeskModelPermissions.swift` |
| Access sets, command sandbox compile | `Sources/ContextCore/AccessPresets.swift` |
| Named Keychain items: validation, reserved list, argument forms, card lines | `Sources/ContextCore/KeychainItems.swift` |
| Trusted-command matcher | `Sources/ContextCore/AgentCommandPolicy.swift` |
| External boundary: helper check, planner, policy, launch, teardown | `Sources/ContextCore/ExternalSandbox.swift`, `NonoRuntime/`, `scripts/prepare-nono.py` |
| Relay for app-owned MCP servers | `SandboxRuntime/` |
| Codex wiring | `Sources/CodexAdapter/CodexIntegration.swift` (`boundary`), `CodexClient.swift`, `CodexConnection.swift`, `CodexConfiguration.swift` |
| Claude wiring | `Sources/ClaudeAdapter/ClaudePermissions.swift` (`ClaudeLaunchPolicy`), `ClaudeIntegration.swift` (`permission()`, `hook()`) |
| App-owned tools | `ChatDirectoryRuntime/` (`server.py`, `_common.py`, `chats.py`, `jobs.py`, `projects.py`, `usage.py`, `ledger.py`, `host_tools.py`, `handoff.py`, `backlog.py`: chat tools, `--app-state` read-only state tools, `project_diagnostics`, `app_log`, `request_app_restart`, handoff/plan/backlog tools; gates `ChatDirectory.appStateAllowed` and `ChatDirectory.hostApplication`, restart continuation `AppRestart.swift`, Antigravity cheat sheet `AntigravityToolGuidance.swift`), `BrowserRuntime/`, `UserChromeRuntime/`, `MailRuntime/` |
| Settings proposals | `Sources/ContextCore/SettingsProposals.swift` (inbox, shared instructions, `SettingsProposalOutcome`), `Sources/ContextDesk/SettingsProposalView.swift` (card and sheet), `DeskModel.swift` (apply, reject, continuation) |
| Settings UI | `Sources/ContextDesk/ProjectSettingsView.swift`, `ProjectPermissionsView.swift`, `SharedRootsSettings.swift` |
| Ledger and review | `Sources/ContextCore/CapabilityLedger.swift`, `Sources/AgentContract/AgentRuntimeEvents.swift`, `.agents/skills/access-review/` |
| Agent-facing instructions and refusal texts | `Sources/ContextCore/AgentAutonomy.swift`, `sandboxCommandInstructions` in `ClaudeIntegration.swift`, `boundaryCommandInstructions` and the refusal texts in `ClaudeBoundary.swift` |
| Build under the boundary | `scripts/swift-task.py` (`SWITCHBOARD_EXTERNAL_SANDBOX`) |
| Skills in chats (user and project) | `Sources/ContextCore/ProjectSkills.swift`, `Sources/ClaudeAdapter/ClaudeSkills.swift`, `CodexClient.swift` (`refreshProjectSkills`) |

Profile rename correction (2026-11-14): extension Save sends profileRenamed metadata over
the existing native connection (channel 3). Only that connection's profile name changes,
including its saved paired name; grants, pairing, sessions and tab leases stay unchanged.
No permission invariant or decision changes. Live verification is pending.

Chrome setup UX (2026-11-14): code-first discovery uses the existing app-owned
native coordinator (channel 3). resolve-pairing-code is authenticated with the
app's control token; it returns metadata only for a unique live unpaired profile.
Missing/duplicate codes fail closed; explicit Pair still revalidates the code.
Discovery and automatic status refresh never pair/select/grant. Saved profile
selection remains explicit and does not move existing chat grants. Clipboard copy
runs only on the user's popup click, with no new extension permission.
No role, boundary, grant invariant or taken decision changes. Live UI checks pending.


Attachment read parity (2026-11-14): channel 1 compiles the existing app-owned
attachment read policy in the shared external-boundary planner, for both providers.
Only `dropped-files` and `mobile-photos` are added read-only, never the app data root
or provider credentials. Claude's native Read/sandbox policy uses the same root list.
Stores are created before planning so an existing worker can read its first later
attachment; new/resumed workers receive the grants after the app update. Already
running old workers require replacement/restart. This preserves the existing Claude
store-wide attachment policy; per-chat attachment isolation is not introduced.
No role setting, access set, ledger reason, approval or taken decision changes.
Regression checks and live verification: see docs/improvements.md.

User Chrome extension tools (2026-11-14): channel 3, the existing `switchboard_user_chrome`
server and extension. New typed arguments only: `x,y` (pixels of the extension's own latest
screenshot of the leased tab, refused after a scroll, resize or navigation), click variants,
a closed key list with modifier chords, `set_value` (select option or checkbox state),
`waitSeconds` (at most 10) and a screenshot `clip`. No caller code, CDP command, selector or
path is accepted. The sensitive-field rule now also covers a point under a coordinate click,
the focused element for type and printable keys without a ref, and file inputs (use upload).
Reads report form values of non-sensitive controls only. Input by ref works in same-process
frames; out-of-process frames stay refused. Hover, drag and authenticated fetch were left out
(handoff defaults, not user decisions). Observation stays read-only (`readOnlyHint`), input
stays destructive. The extension reports a feature revision; the coordinator refuses newer
arguments for an old extension before journaling. No grant, lease, journal or boundary change.

Claude connector scopes (2026-11-15): the existing boundary launch preserves the
profile OAuth document's actual scopes in CLAUDE_CODE_OAUTH_SCOPES. The access token
still travels only through fd 3; no credential grant or role change. In installed
Claude Code 2.1.325, AV defaults fd credentials to inference/upload scopes and the
connector loader returns early without user:mcp_servers. Inherited scopes are
replaced, never unioned; absent metadata adds no connector scope. Codex is unaffected
because this is the Claude-specific credential transport. Live verification pending.

My Chrome tab ownership (2026-11-18): the app-owned coordinator and extension
enforce per-chat tab leases through channel 3. Selection of a tab already leased
to the requesting chat reuses its current lease under that chat's existing grant.
A lease held by another chat blocks selection and identifies its owner. Selecting
an unleased existing tab still requires explicit user selection. A single control
on the right side of each chat opens a list of that chat's managed tabs and their
activity. The user can release a single lease from this list or the
Chrome extension popup. The app uses the coordinator's private control token.
The extension verifies the popup sender and removes the exact lease before
notifying the coordinator over the paired native connection. Release preserves
the open Chrome page, the chat's My Chrome grant and other leases.
External actions still require the applicable authorization. Transport errors
with uncertain outcomes prohibit replay.

My Chrome visual indicators (2026-11-18): channel 3 uses the extension's existing
debugger access to draw a passive outline, a badge with a shadow below it, and a temporary agent pointer in the
leased HTTP(S) tab's top-level document. The extension supplies the fixed overlay
and draws the pointer from its own mouse dispatch coordinates. The overlay runs
in an isolated world, ignores page input and follows the tab lease lifecycle.
This uses the existing extension permissions and requires an active lease.

My Chrome file uploads (2026-12-17): channel 3 extends `switchboard_user_chrome_upload`
(extension revision 4, runtime revision 6) to accept a `<label>`, wrapper, upload trigger button `ref`, or
screenshot `x,y` coordinates using `Page.setInterceptFileChooserDialog`, `Page.fileChooserOpened`,
`DOM.resolveNode`, and `DataTransfer` injection in the frame's isolated world, plus authenticated
`upload-chunk` staging up to 15 MiB combined. The coordinator keeps validating project-local regular files
with `O_NOFOLLOW` and sends bytes only; the extension still receives no local paths and does not require
Chrome's "Allow access to file URLs" toggle. Sensitive fields stay refused, interception is always disabled
in `finally`, `window.showOpenFilePicker()` pickers without a `backendNodeId` fail closed, and no role,
boundary, grant, or journal invariant changes. Live verification in regular Chrome (including LinkedIn Easy
Apply) is pending.

My Chrome per-chat `actionId`, lease-fence, compact observations, and Antigravity browser guidance (2026-12-18, runtime revision 7, extended to extension revision 5 / runtime revision 8): channel 3 only (no new grants, roles, approvals, or auto-retries; invariant 13 strengthened). `UserChromeRuntime/server.py` scopes explicit string `actionId` values per chat via idempotent `scoped_action_id` (`act_<32hex>`) in both `mcp()` and `Coordinator.execute()` without altering the `actions (id TEXT PRIMARY KEY, chat, operation, state)` table schema (one-time transactional `PRAGMA user_version 0 -> 1` migration with `0600` `.pre-v1.bak` backup duplicates legacy rows so rollback remains safe); non-string `actionId` values fail closed with `invalid_params`, and omitting `actionId` generates a UUID. After any `unknown` outcome on an `input` or `upload` mutation, `Coordinator` sets `observationRequired: true` on that `leaseId` and rejects subsequent `input`/`upload` mutations on the lease with `unknown_outcome_observe_required` before journaling until a successful `read`, `find`, `screenshot`, or `verify` clears the fence (`release` stays allowed). `read` (`mode=full|controls|text`, `maxTextChars`, `textOffset`, `maxControls`, `controlsOffset`) and `find` (`maxControls`, `controlsOffset`, Python `textExcerpt`) shape responses under `--max-observation-bytes` (`9000` UTF-8 bytes for Antigravity, below Antigravity CLI 1.5.26's measured `10240`-byte offload cutoff; `24000` default for Claude/Codex). Extension revision 5 (`1.4.0`, `UserChromeExtension/page.js`, `controller.js`) adds text-free `controlsOnly` scanning up to 800 interactive controls (filtering non-interactive layout ARIA roles so forms below long descriptions are not truncated), inline `options` snapshots (`readComboboxOptions`, up to 15 visible `[role="option"]` items with live refs) after combobox `click`/`type`/`key`, and typed `input(action="batch", steps=[...])` (1–15 ref-only `click`/`type`/`key`/`set_value` steps, gated by `required_revision == 5` before journaling, re-checking `expectedURL` and `documentToken` before every step and stopping fail-fast on the first error or dialog without replaying completed steps). `Sources/ContextCore/BrowserGuidance.swift` delivers localized RU/EN `switchboard_user_chrome` and `switchboard_browser` guidance through `ACPIntegration.SystemPromptContext` (with byte-identical golden SHA-256 for non-browser sessions) and syncs shared DOM-first / `actionId` / `batch` / `browser_eval` rules across Claude, Codex, and `BrowserRuntime/server.py`. Wave 3A-2 (2026-12-19): consolidated Claude (`appChromeInstructions`), Codex (`UserChromeConfiguration.instructions`), and Antigravity (`antigravityUserChrome`) User Chrome guidance into one localized RU/EN builder `BrowserGuidance.userChrome(style:language:)` (channel 3 guidance only; no permission or grant changes). Live verification of rev 7 passed (`8126EB17`); rev 5/8 live verification pending reload in `chrome://extensions`.

### PsyWiki remote attachments (owner decision, 2026-12-06)

Native iOS and web clients may stage readable recordings over HTTPS in private
owner-scoped Supabase Storage for up to 24 hours. An owner may include a client
name and meeting date in chat. Transcript contents stay on the Mac. The original
basename travels as a private object and expires with the bytes. A remote command
does not grant access to another chat or project. The app-owned Mac delivery path
must validate the command binding before writing into chat-scoped storage.
The owner authorizes a separate PsyWiki commit and push for a requested date
correction. Keep audio disabled until physical cleanup and host delivery work.

The host checks attachment IDs against owner, device, project, chat and immutable
command, verifies size, file signature and SHA-256, then acknowledges the bytes.
Incoming originals live outside the shared photo stores. An interactive project
role receives a read-only grant for its own inbox, derived from project and chat
identity. Scheduled jobs receive no inbox grant. The existing remote file viewer
also excludes the canonical project-relative clients/ subtree.
For a project with the transcript-job entry point, an interactive project role
gets one writable journal directory per recording delivered to its chat. The
host derives the directory from the local project path and verified audio digest.
The grant excludes the journal parent and other recordings. The host publishes
only fixed stage values, the digest and a validated encrypted receipt path.

The host may publish bounded photo previews to the same owner’s shared chat history.
It resolves received originals under that project and chat inbox, and legacy JPEGs
only in the command folder registered to that chat. Preview copies omit the original
basename and remain local to the chat after the temporary transfer files expire.

### Plan cross-review

An explicit `/cross-review`, `/project:cross-review` or `$cross-review` command (including
`--resume` for a paused or failed run in the same chat) in an interactive Antigravity, Claude
or Codex chat authorizes that cross-review run to send plan material to an isolated reviewer (user
decision 2026-12-07, updated 2026-12-18 and 2026-12-19 decision `3.2`). The fixed `review_plan`
app-owned tool uses channel 3 through the existing chat MCP server. Its ephemeral exchange folder
is supplied by the app and stays outside the project's grants. Arguments contain only a bounded
text payload, round number, and optional typed `summary` (max 600 bytes), `feedback_summary`
(max 600 bytes), `reviewer`, and `effort` fields on submission (never on status checks). Each
round can be submitted once, in order, within the user's two- or three-round budget. Submission
and status checks return immediately without blocking the single-threaded MCP server
(`{"status": "pending", "round": N, "wakeup": true}`); the author ends its turn and Switchboard
queues one fixed app-owned wakeup message per completed or failed round (persist-before-send
idempotent per `(reviewID, wakeAttempt, round)`, Invariant 13). Switchboard mirrors submitted
requests and completed results into an app-owned, owner-only durable folder
(`cross-reviews/<chatID>/<reviewID>`, mode `0700`, outside every agent sandbox) and persists
bounded stage summaries on `Chat.crossReview` so progress survives turn stops and app restarts
until explicitly dismissed. While a submitted round is running or its wakeup is queued, the
ephemeral folder stays open across the app-woken turns of that single run; it is still deleted
immediately to revoke `review_plan` on user stop, review failure, turn completion without a
pending/woken round, final round completion, agent reset, or app shutdown.

The default reviewer is Claude Fable 5.2 High for Antigravity and Codex authors, and
GPT-6.2 Astra High for Claude authors. Explicit `--author`/`--executor` and `--reviewer`
command flags are authoritative: a command-specified reviewer/effort is locked and cannot
be overridden by `review_plan` arguments; without a command flag, `review_plan` may select
only an app-validated Claude or Codex model and effort (Antigravity remains author-only;
unknown or unsupported targets fail closed without substitution). The reviewer uses that
provider's app-owned account and isolated generation recipe with tools disabled. The app
strips metadata keys and supplies only the author's submitted material, without
automatically accessing any chat history, files or credentials. A stopped or finished
author turn revokes the tool. A worker retained for background tasks can keep its existing
MCP configuration, but the revoked server no longer lists or serves review. A failed or
uncertain provider call ends the loop without replay. Scheduled turns receive no review
grant.

### ACP agent: Antigravity (2026-12-08; Gemini CLI retired 2026-12-19)

ACP (`Sources/ACPAdapter`, Antigravity) runs under the external boundary (`nono`) for eligible restricted roles and falls
back outside it when ineligible: the agent's own process executes its tools, and Switchboard sees an action only when the
agent sends `session/request_permission`. The app answers such a request from the profile (refusal for a read-only role,
a write outside the roots, shell off, network off, an unattended turn) or with the user's click, always `allow_once` or
`reject_once`. A request outside a running turn is answered `cancelled`. Restricted roles without prompts (Reader; Routine
operator outside the boundary) are refused, because they would need automatic approval of actions the role does not cover.
The refusal is part of the descriptor (`AgentPermissionSupport.requires`, `AgentRoleRequirement`), so the composer shows
it in red and does not send; the adapter checks it again on every turn.

Scheduled jobs (user request 2026-12-09: scheduled jobs on Antigravity; Gemini CLI removed in Wave 2B-1, 2026-12-19,
with read-only viewing kept for any historical chats and decode-compat kept for `JobEngine.gemini`). Antigravity runs
scheduled jobs as chats of its connection (`scheduledJobs`, descriptor capability `scheduledExecution`). A scheduled turn
and a turn of a role without prompts are unattended (`ACPTurn.attended` is true only for an interactive turn of a role
that asks). `ACPIntegration.decide` answers an unattended turn:

1. Antigravity under the external boundary: the same boundary decision as an attended Developer chat (`allow_once`
   with `boundary` inside, `reject_once` with `denyList` and `outsideBoundary`), except that anything that would ask
   (ask list) is refused with `unattended`, because nobody can click. Never `allow_always`.
2. Routine operator on Antigravity: the adapter declares `AgentPermissionSupport.enforcesAuditRoles` (only while the
   boundary is not rolled back), so the role is judged and run as written (`running`), not in audit mode: it plans the
   boundary with the role's own roots, sandbox and deny list and its ledger rows are real decisions, not `(audit)`. An
   unattended turn that is not under the boundary (ineligible project, missing helper) and not unrestricted keeps every
   request refused with `unattended` (invariant 9). The composer accepts the role for interactive Antigravity chats
   too, with the same unattended answers: narrower than Developer, no prompts. Codex and Claude keep audit mode on fallback.

Unchanged: the job precondition stays editor-only, scheduled runs get no `switchboard_user_chrome`, no credential is
copied and Antigravity keeps its isolated profile. Quota admission: Antigravity admits Gemini models from the "Gemini
Models" group of `usage --json` and waits for others (`ScheduledLimitPolicy.antigravity`). ACP has no account identity:
the connection's sign-in epoch is the run's account binding, so a reconnect or new sign-in ends a quota wait.
Wave 2C (2026-12-19): removed the legacy print-mode `ClaudeJobRunner` actor (`~/.claude` external CLI path),
`AgentIntegrationFactory.claudeRunner`, and runtime `ManagedJob.acceptsExternalPolicy` branching in
`ScheduledExecution.swift` (`ManagedJob.acceptsExternalPolicy` stays decode-only for legacy storage). All scheduled
Claude jobs run through `ChatScheduledExecutor` + `ClaudeIntegration` under the app's role and external-boundary model;
no grant, role, or approval behavior widens.
Wave 2D (2026-12-19): removed legacy `PortableWork` / `HandoffSummary` / `HandoffEditor` (`.contextHandoffV1`,
`DeskModel.routines`, `buildHandoff`) and external schedule import (`ScheduledJobs.swift`, `ScheduleImport.swift`,
`ScheduleControl.importRequest`; `TOMLDecoder` moved to test-only on `ContextCoreTests`). Legacy `handoff:*` and
`portableRoutines:v1` SQLite rows and `Chat.handoffOrigin` / `ManagedJob.routine` decode compatibility stay intact for
downgrade safety; no role, grant, or sandbox boundary widens.

Operator (user decision 2026-12-08, replaces the same day's refusal): accepted for every ACP agent. The role restricts
nothing, so the app answers each `session/request_permission` of an Operator turn with `allow_once` itself, from the
profile (`isUnrestricted`, invariant 5), per chat and per turn; a role change applies from the next turn. Never
`allow_always`; a request that offers no `allow_once` is refused. Each answer is a ledger row `allowed` with reason
`unrestrictedRole`. The agent is not started with `--dangerously-skip-permissions` and the app writes no rule into the
agent's settings: one process serves every chat, so either would reach chats with other roles. Accepted consequence:
an Operator ACP chat acts on the whole Mac with the user's `HOME`, as Operator does for the other providers.

Known gap, accepted for this state: an action the agent does not ask about is not seen and not refused. The agent's
own mode and permission rules (its settings, project rules) decide what it asks. Not checked live with negative tests
yet (write outside the project, a pre-authorised rule, a sub-agent action).

Antigravity (`AntigravityProfile`, updated 2026-12-08, user decision: external boundary option 1):

- Dedicated Switchboard profile (`~/Library/Application Support/Switchboard/antigravity/`): replaces the earlier
  same-day shared-profile exception. Verified on installed CLI `1.5.26`: `--gemini-dir <home>/.gemini` redirects all
  Antigravity config, conversations, brain and state into Switchboard's own folder, and
  `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true` stores OAuth tokens in
  `<home>/.gemini/antigravity-cli/antigravity-oauth-token` instead of the shared macOS login Keychain. `antigravity
  usage --json` has no `--gemini-dir` flag and receives `HOME=<home>` for that command only so it reads the same token
  file. Sign-in and sign-out stay local to Switchboard; the user's `~/.gemini/` and login Keychain are never read,
  copied or mutated (invariant 11).
- External boundary (`nono`, channel 1 + channel 2): eligible restricted Antigravity chats (Developer) run in dedicated
  per-chat worker processes wrapped in `nono` (`ExternalSandboxPlanner`, same policy as Codex and Claude: project roots,
  extra folders, shared roots, access sets, `.env` protection + dev `.env` read-only, Keychain closed, mediated `git`,
  `gh`, `codesign`, `security` for named Keychain items, `pgrep`, Docker socket, per-chat `$SWITCHBOARD_SETTINGS_PROPOSALS`,
  read-only `~/.agents/skills` when present). Antigravity's own `--sandbox` is not passed inside `nono` (invariant 8).
  A settings or role change that changes `plan.authority` stops the old worker process group (`ProcessGroupTerminator`)
  and cleans its worker folder before starting a new worker and resuming the session (invariant 10).
- Prompts under the boundary: `ACPIntegration.decide` applies the role's `commandInspection` (`deny` list with the
  mediated Keychain-item exemption → `reject_once`, reason `denyList`; `ask` list → user prompt, reason `askList`;
  writes outside roots/inbox → `reject_once`, reason `outsideBoundary`) and allows ordinary inside-boundary requests
  with `allow_once` (reason `boundary`). Ineligible chats (command sandbox off, unrunnable trusted command, missing
  helper, rollback switch) fall back to the primary ACP process with a visible RU/EN notice and user prompts
  (invariant 9); Operator runs on the primary process without `nono` (`unrestrictedRole`).
- Rollback switch: `defaults write local.daniil.switchboard AntigravityExternalBoundaryOff -bool YES`, then restart the
  app; Antigravity chats return to the primary process with prompts.
- Live turn progress digests (2026-12-18, `AgentCapability.liveProgressSummary`, `AgentGenerationRequest.Recipe.turnProgressV1`,
  `ACPGenerationRunner`): long-running Antigravity turns periodically (~every 60s after 45s) or on manual refresh summarize
  bounded turn observations (thinking tail, tool headlines, `update_steps`) via a dedicated isolated `antigravity acp` worker
  on a lightweight Antigravity model (`gemini-helium` at `low` effort, falling back to `gemini-4-hydrogen`/`gemini-4-carbon`).
  The worker runs inside `nono` (`filesystem: .readOnly` on an empty `0o700` `.turn-progress-workspace`, `shell: .off`,
  `browser: .off`, `connectors: .off`, `approvals: .blocked`, zero attachments/workflows/MCP servers, Keychain closed) and
  fails closed immediately on any `tool_call` update or `session/request_permission`. It never copies credentials, never
  crosses to another provider, and never replays a request ID.
- Accepted residual (same as Codex `CODEX_HOME/auth.json` under `nono`): because `antigravity` itself runs inside the
  `nono` boundary and reads/refreshes its own file token under `providerHome` (`Switchboard/antigravity/`), shell
  commands inside the sandbox can technically read that token file, while the macOS login Keychain, `~/.gemini`,
  `~/.ssh`, `~/.aws`, `.env.production` and every ungranted folder stay closed by the OS.
- Roles: Developer, Operator and (2026-12-09, see scheduled jobs above) Routine operator are accepted
  (`roleRequirements = [.fileWrites, .shell, .network]`, `enforcedRules = [.commandInspection]`). Editor and Reader stay
  refused with `unsupportedPermissions` while fallback paths remain outside the boundary.
- Executable: only the app's install of the pinned build (`AntigravityProfile.pinnedArchive`, SHA-256 checked by
  `BinaryArchiveInstaller`; the remote ACP registry and `npx` installer were removed in Wave 2B-2, 2026-12-19, so
  opening Settings makes zero registry network requests and ignores any legacy `<agents>/catalog.json` cache); never an
  `agy` from PATH or Homebrew. Inherited `AGY_*`, `GEMINI_*`, `GOOGLE_*` and cloud
  credentials are removed from its environment; self-update is off.
- App-owned tools (channel 3, added 2026-12-08): ACP sessions (`session/new`, `session/resume`, `session/load`)
  attach `switchboard_browser` (isolated agent browser, using `BrowserProfileStore` and `BrowserLaunchPolicy`),
  `switchboard_user_chrome` (paired Switchboard Chrome extension, when `userChromeEnabled`, `browser == .appAndUserChrome`,
  interactive turn, and valid `AgentUserChromeGrant`), and `switchboard_chats` (`ChatDirectoryRuntime/server.py`:
  always-on chat tools, interactive `Developer`/`Operator`-only `--app-state` read-only state tools, `project_diagnostics`,
  `app_log`, `request_app_restart`, handoff/plan and backlog tools under the same per-project and
  role gates as Claude and Codex, plus `--max-observation-bytes 9000` inline budget shaping in
  `ACPIntegration.chatDirectoryServer`; `antigravityProfile.traits` includes `.chatDirectory`). Under the external boundary
  (`nono`), each worker runs `ExternalSandboxHost` outside the sandbox, writes the real commands to `servers.json`, and
  passes `mcp_relay.py` commands to `antigravity acp`; on the primary process (Operator/fallback), the direct commands are
  passed. Changing browser attachment, `userChromeGrant` or `chatDirectory` replaces the boundary worker (invariant 10) or
  re-attaches the primary session. Verified on `antigravity acp` 1.5.26: stdio `mcpServers` are spawned on `session/new`
  and `session/resume`; `antigravity-client` probes `server/discover` first and falls back to `initialize` + `tools/list`
  on JSON-RPC `-32601` (`UserChromeRuntime/server.py` updated to return `-32601` for unknown methods;
  `ChatDirectoryRuntime/server.py` already returned `-32601`).
- Phone/Web remote start (2026-12-10): `antigravityProfile.remoteAgent` is `"antigravity"` (`RemoteModelOption.antigravityAgent`); `createRemoteChat` checks `AgentPermissionSupport.unmet(permissions)` before session creation so roles Antigravity does not support (Reader, Editor) fail closed (`invalidCommand`) without creating a chat. Scheduled runs: see above (2026-12-09, not yet checked live). Verified live (2026-12-08, build 623/625; 2026-12-10, build 641): isolated sign-in and
  `usage --json`, `SWITCHBOARD_EXTERNAL_SANDBOX=1`, `nono` `shims/git` first in `PATH`, zero prompts for ordinary commands
  (`boundary`), OS `Operation not permitted` on `ls ~/Documents`, `sudo` refused without prompting (`denyList`), live
  `switchboard_browser` (`browser_open`/`browser_close`) over `mcp_relay.py` in Developer chat `2e09c573`, live `askList`
  prompt (`rm -rf` on nonexistent path), live `ask_question` → `elicitation/create`, live `invoke_subagent`, and live
  `switchboard_chats` (`request_app_restart` round-trip with automatic continuation, `app_log`, `project_diagnostics`) in
  Antigravity. Not yet checked live: scheduled Antigravity run in UI, scope replacement, fallback notice, mediated
  `git push`/`gh`, rollback switch, and `switchboard_user_chrome` in Antigravity.
- Interactive elicitation (2026-12-10): `ACPClientCapabilities` now advertises `elicitation.form` and `elicitation.url`,
  and `ACPIntegration` answers `elicitation/create` and `elicitation/complete` during active attended turns (`AgentInteraction`
  `.form` / `.link`, failing closed to `.unsupported` on non-HTTPS URLs or unknown schemas). Outside a running turn or when
  cancelled it answers `cancel`; in unattended turns (scheduled jobs, Routine operator) it declines automatically (`decline`,
  ledger `denied` with `reason: "unattended"`). No permission boundary or grant changes.
- Mediated `security find-identity` and ACP refusal visibility (2026-12-11, updated 2026-12-12, channel 1/2 parity + UX fix):
  - `AgentCommandPolicy.inspectRestriction` (shared by Claude's command hook and `ACPIntegration.decide`) exempts bare
    unquoted `security find-identity …` with safe redirections only (`AgentCommandPolicy.isSigningIdentityLookup`) from the
    role's `security ` deny entry whenever running under the external boundary (`boundary == true`) with shell enabled
    (`effective.shell == .on`), including projects without `apple-signing` (user decision 2026-12-12, seen live in `fringe`
    chat `011E9F28`): when `apple-signing` is off, `nono` closes the entire Keychain at the OS level (`deny_keychains_macos`,
    or refuses `find-identity` via `invocation_policy` when only `keychainItems` are listed), so letting the command reach
    `nono` lets the agent see the real sandbox result, explain the missing signing access, and propose
    `addPresets: ["apple-signing"]` instead of having Antigravity `1.5.26` abort the turn on `reject_once`. `nono` remains
    the enforcement; absolute paths, quoted names, unsafe redirections, other `security` forms, and fallback paths
    (`boundary == false`) stay denied with `denyList`, and both `ACPIntegration.refusalNotice` and
    `ClaudeIntegration.roleDenyRefusal` now name `apple-signing` in RU/EN.
  - On `reject_once`, Antigravity CLI `1.5.26` cancels its own cascade (`CancelCascadeInvocation`) and resolves `session/prompt`
    with `stopReason: "end_turn"` without calling the planner again. `ACPIntegration` now detects an `end_turn` with no
    assistant text after an app-side refusal and finishes the turn as `.failed` (`stopReason: .refusal`) with a localized
    RU/EN explanation naming the reason and target; `ACPTurn` also preserves `.rejected` through intermediate `in_progress`
    and final `failed` updates. No grant, ledger reason or retry policy changes.
- App-owned system instructions on Antigravity (2026-12-12, channel 1/4 instruction parity):
  - Verified on installed `Antigravity ACP Server 1.5.26`: `initialize` advertises `_meta.antigravity.systemPrompt.append: true`;
    `handleSessionNew` (`session/new`) merges `params._meta.antigravity.systemPrompt.append` into `sessionCustomAgent`
    (`PromptSectionCustomizationConfig.AppendPromptSections`, title `acp_system_prompt`), whereas `handleSessionLoad`
    (`session/resume`, `session/load`) only sets `TurnOverlay` and does not update an existing conversation's materialized
    prompt sections (verified live in session `e93b1085`: `TurnOverlay` updated `mcp.sock`, while `acp_system_prompt` remained
    absent on resume).
  - Before, Antigravity workers under `nono` received `$SWITCHBOARD_SETTINGS_PROPOSALS` and the writable inbox grant, but
    `ACPAdapter` never delivered `AgentAutonomy.instructions()` or `SettingsProposalInbox.instructions()`, so Antigravity chats
    did not know how to propose project settings (`addFolders`, `addPresets`, `addKeychainItems`, etc.) after a boundary refusal
    (seen live in `switchboard-chat:467F54F0-BD38-4669-B1AC-1CA5E51834D7`, project `fringe`).
  - Now `ACPAgentCapabilities` decodes `_meta.antigravity.systemPrompt.append`, `ACPIntegration` sends
    `_meta.antigravity.systemPrompt.append` on `session/new`, `session/resume`, and `session/load` whenever advertised
    (`AgentAutonomy.instructions()` always, plus `SettingsProposalInbox.instructions()` only under the external boundary),
    and `ACPSessionRecord.systemPromptDigest` tracks the last delivered instruction digest. New chats receive instructions
    natively via `session/new` without extra `session/prompt` blocks; pre-existing resumed sessions (`systemPromptDigest == nil`)
    and sessions whose boundary mode changes also receive one `<switchboard-instructions>` block on the next turn's
    `session/prompt` (mirroring Codex 0.167.0's resumed-context delivery). Servers without the capability
    receive no `_meta` field or extra block. No new grant, role, approval, ledger reason or retry policy changes.
- App-owned IMAP/SMTP mail connector (`switchboard_mail`, channel 3) and ACP `.mcp.json` support (channel 1) (2026-12-14):
  - `MailRuntime/server.py` is bundled as an app-owned stdio MCP server (`switchboard_mail`) attached whenever a chat's
    resolved role has `connectors != .off` (`.mail` add-on or preset role with connectors) and a mail account is enabled
    in App Settings → Advanced → Mail (`SavedState.mailAccount`, App Password stored in macOS Keychain under
    `Switchboard.Mail.v1`, reserved in `KeychainItemRule.reserved`). Under the external boundary (`nono`) it runs outside
    the sandbox behind `mcp_relay.py` across Antigravity (ACP), Claude, and Codex; credentials are served in memory only
    over Switchboard's owner-only Unix socket (`~/Library/Application Support/Switchboard/mail/b.sock`, mode `0600`) using
    a per-chat capability file (`0600`) outside every agent-writable root (invariant 11).
  - Read tools (`mail_mailboxes`, `mail_list`, `mail_search`, `mail_read`) run silently without marking messages read;
    write tools (`mail_draft`, `mail_send`) are exposed only on interactive chats with `connectors == .askWrites` or `.all`
    (`--allow-writes`) and always block on an app-side `PendingAction` approval card in Switchboard before touching
    IMAP/SMTP, recording `connectorWrite` in `CapabilityLedger`. `switchboard_mail` is reserved in `ProjectMCPServers`.
  - `ACPAdapter` (`ACPIntegration.projectMCPServers`) now also passes approved project `.mcp.json` servers (`stdio` and
    `http`, matching `ProjectMCPServers.approved`) directly into ACP `session/new`/`session/resume`/`session/load`
    (channel 1, inside the boundary, never relayed through `mcp_relay.py`), included in `BoundaryScope` so approval changes
    replace the worker (invariant 10).
