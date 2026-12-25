# Permission model

The single reference for roles, project access settings, the command sandbox, the external boundary
and approvals. Read it before any change in these areas, including a one-line fix. If a change makes
a statement here false, update this file in the same commit.

State described: 2026-12-25. Sections 1-4 are the model and change rarely. Section 5 is the current
implementation state and changes with every delivered step.

Historical rollout diaries and retired-surface logs (2026-11 – 2026-12) live in
[`guides/archive/permissions-history.md`](guides/archive/permissions-history.md). Local design
history (not in git) lives in `docs/improvements.md`. Where any older document disagrees with this
file, this file wins; fix the conflict here or ask the user.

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
| 3 | App-owned tool | An operation on app or host state: browser, chats, user Chrome, mail, process list, load, unified log, app restart | Switchboard itself, outside the boundary, behind the MCP relay; per-chat scope and consent | `browser_*`, `inspect_chat`, `project_diagnostics` |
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

Decided by the user on 2026-11-12. A refusal must cost one step, not twenty minutes of workarounds.

1. Classify the exact error before choosing a route: command-policy denial, missing resource, or
   known nested-sandbox startup incompatibility. Bare `Operation not permitted` alone does not
   identify a missing folder or access set. Preserve the exact error and the active boundary facts.
2. For a real command or resource denial, use the standard app-owned tool when available. Otherwise
   send one access request (channel 4) only for an identified missing grant that can resolve the
   failure; report other blockers without speculative broad grants. Do not search for another
   command, interpreter, path or flag with the denied effect. Denied deletion (`rm -rf`) uses an
   explicit approved route when available; otherwise report the blocker. Never use an alternate
   interpreter. Narrow exception (invariant 8): with confirmed `SWITCHBOARD_EXTERNAL_SANDBOX=1`,
   proactively use SwiftPM `swift build --disable-sandbox` / `swift test --disable-sandbox`, or the
   existing project wrapper. This is channel 1: only the inner SwiftPM sandbox is disabled; nono and
   every external grant stay. The known `sandbox-exec: sandbox_apply: Operation not permitted`
   during manifest-evaluation startup permits this correction only before build, test or plugin
   execution starts. No uncertain action is replayed. Without confirmed external enforcement, do not
   disable the sandbox. Other EPERM, file, network, command-policy and PostgreSQL `shmget` failures
   are excluded. PostgreSQL needs a separately available, authorized isolated test database;
   otherwise report the blocker, never broader grants, the user's database or removal of the
   external boundary.
3. The agent continues the independent part of the task while the request waits, and reports the
   request in its final message if it is still open.
4. The user answers once, on the request card in the requesting chat. The grant is a project
   setting, so no later chat asks again. After the answer the app queues one fixed message to that
   chat; its next turn starts the provider process with the new rights and continues the same task.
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
| CLI sandbox | Claude Code's own Seatbelt sandbox for Bash (Claude's fallback path when ineligible for nono) | `ClaudeLaunchPolicy.sandboxSettings` |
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
    One deliberate exception (user decision 2026-11-13): mediated gh's own sandbox reads
    `~/.config/gh` (read-only), only while its `hosts.yml` holds no plain-text `oauth_token` (the
    token stays in the Keychain). The session and every other command never get it. Second exception
    (user decision 2026-11-20): the `docker` access set opens the Docker daemon socket file inside
    `~/.docker` (`--allow-unix-socket` plus `--bypass-protection` on that one file); the folder and
    `config.json` stay denied.

Process
13. Never retry a turn, an answer or an action after an uncertain transport result.
14. Both providers are checked for every change. A rule added for Claude is added for Codex in the
    same change, or the gap is written into section 5.
15. Every `asked`, `allowed` and `denied` answer records a `reason`. A new reason value updates
    `.agents/skills/access-review` in the same commit.
16. App-owned copy (denial texts, notices, settings) ships in Russian and English.

## 4. Decisions already taken

Do not reopen these without the user.

- **External boundary (`nono`):** pinned, bundled, vendor signature verified before each use. No
  custom broker, no Docker, no runtime download of the helper.
- **Session union & mediation:** session rights are the union of the project, its folders and its
  access-set paths. Mediation is only for Keychain and network-identity commands.
- **Roles:**

  | Role | Files | Shell | Network | Prompts |
  | --- | --- | --- | --- | --- |
  | Reader | read-only, writes only in `research/` | off | on | never |
  | Editor | project only, no extra roots | sandboxed (off for Claude) | off | only writes outside the project |
  | Developer | project + folders + shared roots | on | on | only the ask list |
  | Routine operator | project + folders + shared roots | on | on | blocked: a run never waits |
  | Operator | unrestricted | on | on | never; no boundary |

  Routine operator: when the external boundary (`nono`) is active (Claude, Codex and Antigravity;
  `enforcesAuditRoles`), the role runs as written (`running`), never unrestricted, with its own
  roots, command sandbox and deny list; unattended actions outside the boundary or on the ask list
  are refused. Interactive `Routine operator` chats apply their role add-ons (`My Chrome`,
  `Mail and connectors`), while scheduled runs never receive add-ons. When the boundary is
  unavailable or rolled back, Claude and Codex fall back to audit mode (`wouldDeny`).
  Its deny list is `sudo ` plus the structural rule `denyRootRemoval` (2026-12-25), which replaced the text prefix
  `rm -rf /`: that prefix also refused `rm -rf /tmp/x`. The rule refuses a recursive `rm` of `/`, the home folder,
  `/Users`, `/System`, `/Library`, `/Applications`, `/private`, `/etc`, or of everything directly inside one (`/*`), in any
  spelling the parser sees. Custom roles keep the prefixes the user wrote and do not get the rule.
- **Scheduled runs see no other chat (2026-12-25):** a scheduled run gets `switchboard_chats` with
  `project_diagnostics` and, in the app's own project, `app_log`. It gets no chat list, search, reading or
  `inspect_chat`, and no `request_app_restart` (`--no-restart`; the server refuses the call too). The rule is the same for
  Claude, Codex and Antigravity, whatever the role. A role without diagnostics (Reader, Editor) gets no such server.

- **Developer ask/deny lists:** Developer keeps asking for `rm -r`, `git reset --hard`, `git clean`.
  Developer is denied, with a reason and without a prompt: `sudo`, `launchctl`, `defaults write`,
  `diskutil`, `security`, `git push --force`, `osascript`. `osascript` under the boundary only as a
  mediated command enabled in the role (off by default). `pkill` and `screencapture` are not trusted
  and not mediated.
- **The ask list asks under the boundary too (2026-12-25):** a Claude command on the role's ask list opens one card per
  command (`roleAsk`), without `Allow for this turn`; an earlier answer of the turn never covers it. An unattended run
  refuses it without a settings hint, because no project setting changes a role's list. The boundary is the protection;
  the card is a second question about destructive commands inside it.
- **`rm -r` in the temporary folder (2026-12-25):** under the boundary Claude may run `rm -r "$TMPDIR/<path>"` (also
  `"${TMPDIR}/<path>"`) without a question. The operand is one double-quoted word without a trailing `/`, `..`, globs or
  other variables; the command only reads `TMPDIR` and runs no `eval`, `source` or `sh -c`; the real parent folder lies
  inside the worker's real temporary folder. Accepted residual risk (time of check, time of use): a process of the same
  chat can swap a folder for a link after the check. `rm` then still reaches only what the boundary lets the chat write.
  ACP passes no temporary folder, so Antigravity keeps asking.
- **Shared roots:** opt-in. Nothing is granted until the user adds a folder.
- **Named Keychain items (2026-11-12):** a project may be granted single generic-password items
  (service, optional account) via `addKeychainItems`. Enforcement is nono's argument allow-list on
  the mediated `/usr/bin/security` (exact `find-generic-password` forms, default deny). The whole
  Keychain is never granted; Reader and Editor never get it; reserved prefixes
  (`KeychainItemRule.reserved`, including `Switchboard.APNs` and `Switchboard.Mail.v1`) stay closed.
- **Mediated `git` and `gh` (2026-11-13):** Keychain only for `push`, `fetch`, `ls-remote` in exact
  shapes (section 5), pinned to `https://github.com`; agents lose aliases, custom credential
  helpers, `GIT_SSH_COMMAND`, `GIT_CONFIG_*` injection, non-https protocols, `git pull` (use fetch
  and merge), and `gh auth token`/extensions/aliases. Global git config stays effective (commit
  identity).
- **Claude Bash sandbox decision:** the CLI's own `dangerouslyDisableSandbox` flag is the sandbox
  decision. No text heuristic (`runsSandboxed`) comes back.
- **Refusal under the boundary (2026-11-12):** an action outside the roots fails without asking; the
  agent follows "After a refusal" in section 1 (one access request for a durable project setting, no
  workaround).
- **Docker (2026-11-20):** only through the opt-in `docker` access set, opening the resolved daemon
  socket file and nothing else in `~/.docker`. Never a folder grant of `~/.docker`.
- **Project & development env files (2026-11-21, 2026-11-30):** `.env` and `.env.<suffix>` stay
  closed at the external boundary for all roles and mediated commands (templates `.env.example`,
  `.env.sample`, `.env.template` stay open). Developer reads (never writes) `.env`, `.env.local`,
  `.env.development*`, and `.env.test*` in its own project folder by default unless turned off in
  Project Settings (no settings proposal). Since 2026-12-25 Claude's `Read` tool follows the same rule under the boundary;
  added folders and `node_modules` stay closed to it, and `Write` and `Edit` are refused for every `.env*` file.
- **Provider tokens inside access sets (2026-12-25):** `~/.cache/huggingface/token`, `~/.cache/huggingface/stored_tokens`
  and `~/.huggingface/token` are protected home paths and stay closed even when a grant (the `python` set) opens the folder
  around them. The `vercel` set does open `auth.json` with the Vercel token, because the CLI needs it; its description warns
  about that in both languages.
- **Remote role choice & approval scopes (2026-12-01, extended 2026-12-20):** from Switchboard Web
  (single authenticated owner), the user may assign any desktop composer role (Operator included) to
  a chat from its next message, and may choose desktop approval scopes (`Allow for this turn`,
  `Allow in this chat`) only when the provider offered them (re-verified on the Mac). Regular chat
  composer add-ons stay within project defaults; for `/handoff-plan` steps and staged handoff cards,
  the authenticated owner on Switchboard Web may freely toggle `My Chrome` (`userChrome`) and
  `Mail and connectors` (`mail`) just like on macOS (user decision 2026-12-20; validated against
  `RoleAddOn.allCases`, unknown IDs fail closed). Scheduled jobs stay within the project's job role;
  unknown role IDs fail closed.
- **All projects on the web (2026-12-22):** the Mac publishes active chats of every project except
  deleted ones to the owner's Supabase and accepts the owner's web commands for them
  (`SavedState.remoteProjectIDs`); there is no per-project opt-in. Projects hidden in the Mac
  sidebar are included and listed in a separate web section. Archived chats stay out until restored.
- **Voice dictation with Claude sign-in (2026-12-01):** the Mac app may pass its profile's Claude
  access token in memory only to Anthropic's speech-service upgrade request (`ClaudeDictation`,
  `User-Agent: Switchboard/<version>`, no `x-app: cli`, never logged/retried/refreshed). App UI
  only, not an agent tool. Ephemeral remote dictation packets over owner-scoped Supabase Broadcast
  are accepted for shared writable chats while remote access is enabled; the Claude token stays on
  the Mac.
- **Live reply text on the same Broadcast topic (2026-12-24):** the Mac sends the text and current
  action of the published chat a present phone shows as `live` packets on the private
  `dictation:<owner>` topic. Its row-level security already limits reading and writing to the owner;
  no policy was added or widened. A phone's only `live` packet names the chat on its screen (`watch`);
  the Mac accepts it only for a non-archived chat of a published project, and it starts, changes and
  approves nothing. Commands still go only through `remote_commands`.
- **PsyWiki remote attachments (owner decision, 2026-12-06):** authenticated web clients may stage
  readable recordings over HTTPS in private owner-scoped Supabase Storage for up to 24 hours. The
  Mac host validates owner/device/project/chat/command binding, size, signature, and SHA-256 before
  acknowledging. Interactive project roles receive a read-only grant for their own chat inbox (never
  shared photo stores; scheduled jobs receive none) and, for projects with the transcript-job entry
  point, one writable journal directory per verified recording digest (excluding the journal parent
  and other recordings).
- **Always-on cross-chat reading (2026-12-11):** every interactive chat whose agent supports
  `.chatDirectory` (Claude, Codex, Antigravity) always receives the read-only `switchboard_chats`
  tools (`list_chats`, `read_chat`, `search_chats`, `chat_outline`, `read_messages`, `inspect_chat`)
  through channel 3 without per-chat permission or Operator upgrade. Accepted consequence: cross-chat
  prompt injection remains possible (chat text stays marked as data, not instructions). Diagnostics,
  host tools (`app_log`, `request_app_restart`), and `review_plan` keep their existing role and
  project gates; scheduled jobs remain excluded.
- **Cross-project / task handoff staging (2026-12-17):** regular interactive chats with
  `.chatDirectory` receive `list_projects` and `prepare_handoff` through channel 3
  (`--handoff-inbox`, outside every agent sandbox). Staging creates no chat, executes nothing, and
  grants no cross-project access (invariants 1 and 5); the user reviews and explicitly clicks Launch
  or Dismiss on `HandoffProposalCard`, consuming the staged file once durably saved (invariant 13).
- **Multi-step handoff plans & opt-in `autoAdvance` (2026-12-19, Stages 1a/1b/2; extended 2026-12-20):**
  regular interactive chats with `.chatDirectory` receive `create_handoff_plan` and
  `complete_handoff_step` through channel 3 (`--handoff-plans` + `--handoff-inbox` + `--root`;
  `additionalProperties: False` rejects `auto_advance`, add-on/permission grants, or unknown fields;
  `steps_json` accepted as an exclusive alternative to `steps`; optional per-step `model` and `effort`
  suggestions are sanitized and overridden by manual UI selection). Plan files (`0600` inside `0700`,
  `<= 1 MiB`) live outside every sandbox under `flock`; app-owned control state (including per-step
  `stepOverrides` for `model`, `effort`, and user-chosen `roleAddOns`) stays in `metadata.sqlite`.
  Previous step reports are wrapped in a random nonce tag
  `<previous-step-report-<12hex> untrusted-data="true">`. Every step launch passes one `@MainActor`
  launch gate without auto-retry (invariant 13). Only the user can opt into `autoAdvance` or grant
  per-step `My Chrome` (`userChrome`) / `Mail and connectors` (`mail`) add-ons (macOS or Web) after
  read-only review of remaining steps, binding SHA-256 `planImmutableDigest` and per-step digests
  (`v3` when explicit `roleAddOns` are set); `Operator` is blocked from opting in or auto-launching.
  Each approved step also binds the role's content (`roleProfileDigest`: SHA-256 of role ID, `acceptsExtraRoots`
  and the sorted-key profile), so a custom role that changes under the same ID pauses with `roleChanged` before
  a countdown, on resume and at the launch gate; steps approved before this field are checked by role ID only.
  Changing a step's agent, model or add-ons while `autoAdvance` is on re-signs that step only when its role is
  unchanged; otherwise the choice is saved, the old signature stays, and the plan pauses (`roleChanged`,
  `operatorRoleNotAutoLaunched`, or `planModified` for a step that was never approved).
  Any security-change pause (`planModified`, `proposalMismatch`, `roleChanged`) requires re-approval,
  and `boundaryCrossing` pauses for manual launch before resuming in the new `(project, role)`
  boundary. Editing or skipping a `pending` step writes atomically under `flock` and pauses
  `autoAdvance` with `planModified`.
- **Agent-initiated plan cross-review (`start_cross_review`, user decision 2026-12-21):**
  interactive Antigravity, Claude, and Codex chats with `.chatDirectory` receive
  `start_cross_review` through channel 3 (`--cross-review-inbox`, owner-only
  `cross-review-requests/` outside every agent sandbox). On explicit user request in chat or
  instructions, the agent calls `start_cross_review` (bounded task, rounds 2–3, optional
  reviewer/author/effort/resume; at most one pending request per chat); Switchboard validates and
  consumes the request file once (invariant 13) and queues a `/cross-review` turn for that chat on
  clean turn completion without an extra confirmation click. Accepted consequence: relies on
  prompt/instruction gating so an erroneous call or prompt injection in an interactive chat can
  spend isolated reviewer tokens (tools disabled, no files/history/credentials, bounded input).
  Stopping or failing a turn discards pending requests; active cross-reviews reject duplicates;
  scheduled jobs and chat-search chats remain excluded.
- **Cross-agent coding worker (`run_coding_worker`, user decision 2026-12-22):**
  interactive Antigravity (Gemini) chats in built-in writable roles (`Developer`, `Operator`;
  `ChatDirectory.codingWorkerAllowed(roleID:)`) receive `run_coding_worker` through channel 3
  (`--coding-worker`, owner-only per-chat `coding-workers/<chatID>/` outside every agent sandbox)
  when enabled in App/Project Settings (default on, Claude Opus 5.6, effort `medium`, `--max-turns 35`,
  20-minute wall-clock timeout) and `useSubagents != false`. `server.py` validates bounded typed
  fields (`additionalProperties: False`), rejects concurrent runs per chat (`active.json`), drops
  `<id>.request.json` (`0600`), and returns immediately (`wakeup: true`) so Gemini ends its turn
  without parallel workspace edits. Switchboard consumes each file once (invariant 13) and launches
  Claude CLI (`ClaudeCodingWorkerRunner`, `--no-session-persistence`, `--max-turns`, wall-clock
  timeout, `ProcessGroupTerminator`) compiled from the parent chat's exact `AgentPermissionProfile`
  and workspace/worktree (same `nono` external boundary or fail-closed unattended CLI Seatbelt
  fallback, `policy.hooks` enforcing both `Bash` and own-subagent `SendMessage` hooks, approved
  project MCP servers allowed strictly from `AgentPermissionProfile.mcpServers`, `AskUserQuestion`
  disallowed via `--disallowedTools AskUserQuestion` and denied before `unrestricted`, capability
  ledger attributed to parent `chatID`, minimal diagnostics-only `switchboard_chats` without
  `run_coding_worker` to prevent recursion). Stopping
  the chat terminates its worker. Ten changes also revoke running workers at once (invariant 10): project
  roles/access (`updateProjectRoles`), chat role (`selectRole`), chat add-on (`toggleAddOn`), a role or add-on
  change from the phone (`configure`; a model or effort change alone does not), an applied settings proposal
  (desktop or phone), shared folders (`updateSharedRoots`), global and project worker settings
  (`updateCodingWorkerSettings`, `updateProjectCodingWorker`), project deletion, and chat deletion.
  Until the stopped process is gone (`stoppingWorkers`), the chat starts no turn and no new worker; messages
  wait in its queue, as they do while a worker runs. A request file stays untouched during a turn and is consumed
  after it. A request over 64 KiB (65536 UTF-8 bytes) is refused by `server.py`; the app checks the same limit,
  does not read such a file, and tells the chat once. Boot stops workers left by a previous launch before it marks their
  chats interrupted: only processes with a `cw:` chat label whose owner process is dead (or, in this instance,
  that no run owns), checked by PID and start time.
  Completion, plan-mismatch escalation, timeout, cancellation, or rate-limit/auth failure queues
  one persisted idempotent wakeup wrapped in `<coding-worker-report-<12hex> untrusted-data="true">`.
  A worker that an app exit interrupted wakes its chat the same way once after the next launch;
  a worker the user stopped does not.
  Scheduled jobs, chat-search, `Reader`, `Editor`, `Routine operator`, and non-Antigravity chats stay
  excluded.
- **App-owned project backlog tools (2026-12-19):** regular interactive chats with `.chatDirectory`
  receive read-only `list_backlog` through channel 3; writable roles (`Editor`, `Developer`,
  `Routine operator`, `Operator`; `Reader` stays read-only) also receive `add_backlog_item` and
  `close_backlog_item` (`--backlog-allow-writes`). Paths come strictly from the project root and the
  user-configured central hub (`SavedState.backlogHub`, validated against `SharedRoots.refusal` and
  symlinks, invariant 2). Returned items are marked `untrusted_data: true`.
- **Modular read-only Switchboard state tools (`--app-state`, 2026-12-19) & Operator schedule write tools (`--schedule-control`, 2026-12-21):** `switchboard_chats`
  exposes `list_scheduled_jobs`, `get_scheduled_job`, `get_project_settings`, `usage_summary`, and
  `query_capability_ledger`, adds `search_chats.scheduled`, and enriches `inspect_chat` with resolved
  metadata (read-only `PRAGMA query_only=ON`). Granted strictly to interactive built-in `Developer`
  and `Operator` chats (`ChatDirectory.appStateAllowed(roleID:)`); `Reader`, `Editor`,
  `Routine operator`, custom roles, `nil`, scheduled runs, chat-search, diagnostics-only, and
  `--references` are excluded. All-project read scope with `untrusted_data: true` and redaction;
  `get_project_settings` returns non-secret metadata only (invariant 11). Antigravity receives
  `--max-observation-bytes 9000`. Interactive built-in `Operator` chats additionally receive
  `create_scheduled_job` and `update_scheduled_job` (`ChatDirectory.scheduleWriteAllowed(roleID:)`,
  `--schedule-control`), routing through the existing `ScheduleControl` atomic claim/receipt mailbox
  (`DeskModel.processScheduleControl` with directory-watcher wake); `roleID`, `precondition`, `route`,
  one-time runs, and deletion remain owner-only in the app editor, and timeouts/uncertain persistence
  never auto-retry (invariant 13).
- **Claude `AskUserQuestion` removed from restricted roles (D5, 2026-12-19):**
  `ClaudeLaunchPolicy.toolList(_:)` omits `AskUserQuestion` for all restricted roles (interactive and
  headless/scheduled); `can_use_tool` denies it with `unsupportedTool`. Clarifying questions use
  plain text in chat per `AgentAutonomy`.
- **Legacy `AccessMode` adapter overloads removed (Wave 4A-3, 2026-12-19):** `AgentClient`,
  `CodexClient`, and `ClaudeIntegration` accept only resolved `AgentPermissionProfile`; `AccessMode`
  remains decode-only in `Models.swift`/`AgentRoles.swift`.
- **Stored rights of a newer build fail closed (2026-12-24):** `AgentPermissionProfile` stays strictly typed. Only
  `AgentRole` decoding replaces a profile it cannot read, as a whole, with a read-only one (no network, shell, browser,
  connectors or cookies; approvals `blocked`), and an unknown legacy `AccessMode` reads as `.standard`. `AppStore` first
  copies the database to `metadata.sqlite.pre-downgrade-backup`; if the copy fails, the state is not opened.
- **Retired surfaces (Wave 5A & 5C, 2026-12-20):**
  - Native iOS app (`Mobile/`), `APNs.swift`, `RemoteFileReader.swift`, `remote_files` methods, iOS
    scripts, and channel 3 `install_mobile_app` retired (D2). `Switchboard.APNs` stays in
    `KeychainItemRule.reserved` until post-soak revocation (`5A-SQL`). Switchboard Web, `original:`
    attachments (`remote_attachments`), and Web Push (VAPID) remain active.
  - Chrome IndexedDB transfer (`browser_import_indexeddb`, `ChromeIndexedDB*`) removed (D6).
    `browser_import_session` (cookies + Local Storage), `switchboard_user_chrome`, and
    `switchboard_mail` remain unaffected.
- **Parked browser tabs (channel 3, 2026-12-23):** `browser_assist` is available with the browser itself, to
  every role and to unattended runs. It grants nothing: it only hands the chat's own tab to the user and back.
  "Done" is app state that only the app writes, not an approval and not a chat message; an idle ordinary chat
  also gets one fixed continuation. The app may close a tab that agents left: a parked tab after 10 minutes
  without user activity (30 at most), and recorded task tabs that nobody uses (2026-12-24): 3 minutes after the
  last browser call while the chat works, 3 minutes after the end of its work otherwise. A pending request for the user
  holds the browser, and so does the user's input in that Chrome during the last 10 minutes. It does so
  under `operation.lock` with the profile's current lease, never during a tool call, never repeats a close, and
  never closes a tab of a person, a profile under user control, or a browser with an unknown outcome.
- **Project Overview module (channel 3, 2026-12-23, `ProjectOverview.swift`, `ProjectOverviewCenter.swift`):** off by
  default; only the user turns it on in the project settings. The app reads one JSON file inside the project (relative
  path, no `..`, no symlink in any component, regular file, size limit) and shows it as data: text is never Markdown or a
  command, and links are `https` only and open by a click. It grants nothing to agents.
- **Project card actions (2026-12-23, design approved by the user; `OverviewAction.swift`, `OverviewActionCenter.swift`,
  `OverviewActionScript.swift`):** a button on a card starts one action, from the Mac or the web. Only a person's click
  starts it; no agent tool does. The click names the card's digest; the app reads the project's file again and refuses a
  changed card, an unknown action, a card with an open action, and an action that uses a text the user cannot see in
  full. The request is saved before anything runs and is never repeated: a timeout, a restart, an uncertain delivery or
  an unchanged card gives "not confirmed", and only the user unlocks the card.
  - **Script (channel 1):** the fixed file from the project settings (inside the project, no symlink, regular file), chosen
    only by the user. No shell; the request is JSON on standard input; at most 30 s; one at a time per project. It runs
    inside the external boundary with the project's role for background jobs as written: an `audit` role is not widened
    here, a role without a shell is refused, and without the boundary nothing runs. Its boundary has no relay, no app
    servers and no provider home, and its environment holds no app variables; non-empty `Project.allowedDomains` is
    enforced directly (pinning mediated `git` to `github.com`) and fails closed (`.invalidAllowedDomains`) if no entry
    is a valid hostname. Each run is a ledger row: tool
    `overview_action`, source `overviewMac` or `overviewWeb`, reason `overviewAction` or `overviewActionRefused`.
    The job precondition runner is not used, because it runs with the app's rights.
  - **Handler chat:** one hidden chat per project with the project's chat role and add-ons, like any new chat of the
    project; it gets nothing more, and its approvals reach the user in "Waiting for you". The app writes one message per
    click: the action ID, the exact text the user approved, and the card in a marked block of untrusted data with a new
    marker each time. The click authorizes one action on one card. Actions do not share a turn: the next one waits until
    the turn, its background work, approvals and parked tabs are over. The browser profile of an archived handler chat
    passes to the next one of the same project and agent, and only when its Chrome is closed.
- **Overview coordinator (2026-12-24, `OverviewCoordinator.swift`):** the chat at the bottom of Overview is an ordinary chat
  of one project (the backlog hub, otherwise the first visible project) with that project's chat role and nothing from
  outside the project (user decision 2026-12-25, option 2): no added folders, shared roots, Keychain items, proxy
  credentials or role add-ons, whatever the project settings say (`AgentRole.profile(for:coordinator:)`,
  `Chat.permissions(in:)`). The role is not narrowed to read-only, and Claude, Codex and Antigravity stay selectable. Accepted
  residual risk: with the Developer role it has a shell and may write inside its project folder (`super-wiki`), and it
  reads text of other chats, so an instruction injected there could change files of that project. It has
  one right that other chats lack, `archive_chat` and `unarchive_chat` (below). Otherwise it reads chats and projects through
  the app-owned chat tools, and `prepare_handoff` and `create_handoff_plan` only stage cards that the user launches. It has no
  tool that writes to another chat. Its approvals and
  settings proposals appear above the message field. The text the app adds to each message (`CoordinatorNote`) tells it not
  to do tasks itself; that is only an instruction, and the limits stay those of the role.
  The user may change only its model (decision 2026-12-24): the role follows the project, and the Mac refuses a change
  from the composer and from the phone. The picker offers only agents that have the chat tools (`.chatDirectory`) and can
  enforce the role (`unmet` is empty); when none can, no fallback agent is chosen; another provider starts a new conversation.
  Starting a new conversation or switching provider is refused while undecided cards, queued messages, parked tabs, background
  work, coding workers, cross-reviews, limit-resume, or restart-wait are open. The coordinator is never auto-archived, refuses
  `keepActive` removal and `skipVerifyBuild` toggles, skips `TurnChecks` (keeping real approvals/questions visible on the web),
  deduplicates older active coordinators on boot, and refuses unarchiving an archived coordinator while an active one exists or
  its project is hidden. The coordinator never gets the coding
  worker (`run_coding_worker`), which an Antigravity chat of the same role has.
- **Coordinator archives chats (`archive_chat`, `unarchive_chat`, requested by the user 2026-12-24;
  `ChatArchiveHandling.swift`):** channel 3 (`--chat-archive`, owner-only `chat-archive-requests/` outside every agent
  sandbox), given only to the current interactive coordinator chat (`id == coordinator.chat?.id`), whatever its role. The tool writes a chat ID; the app removes the
  request before it acts (invariant 13), checks that the sender is the current coordinator, and uses the user's own archive
  path. It refuses, without stopping anything, a chat that waits for the user, runs (also sub-agents, background tasks and
  reviews), has queued messages or a scheduled continuation, and a coordinator conversation. A chat that an unfinished handoff
  plan needs takes `allow_unfinished_plan_step`, which the agent may set only after the user confirmed. Accepted consequence:
  that the user asked is an instruction (`CoordinatorNote`), not a check, so a prompt injection could archive an idle chat;
  nothing is deleted, `unarchive_chat` or the archive brings it back, and the chat's event log names the coordinator.
- **Archive and delete with running work (2026-12-24):** archiving never stops work. Every archive path (user, bulk,
  auto-archive, coordinator, card handler) refuses a chat with background tasks, sub-agents, a coding worker or a cross-review
  (`archiveBlockReason`), and automatic ones also keep a chat that created an unfinished handoff plan. A deletion that the user
  confirmed (`canExplicitlyDeleteChat`) does stop that work: it ends the coding worker and cross-review, then the adapter
  terminates the chat's own worker process group and waits for its exit for at most 4 seconds (invariant 10). Events of a chat
  that is being deleted are ignored, and its approval requests are rejected. A chat on an engine process shared with other
  chats (no per-chat worker) only loses its session there; the shared process keeps running.
- **Overview on the web (2026-12-23, `RemoteOverview.swift`, `runRemoteControl`):** for a visible project with the module
  on, the Mac publishes its cards with their actions, metrics, events and routines (at most 48 KB per project) to the owner's
  Supabase, next to the chats it already publishes; the web shows them as data. The owner may start a routine from the web
  with a `control` command (`run_job`). It is the Mac's own `Run now`: only a routine listed on that project's page, with
  the job's stored prompt, role and limits, and never while the routine cannot start. The command carries no prompt,
  role or option. `card_action` starts a card action through the same checks as the Mac, and `unlock_card` releases a card
  after an unconfirmed one. The Mac refuses actions marked for the Mac, and actions that use a text that did not fit into
  the published copy. Any other action is rejected.
- **User activity:** the app reads only which app is in front and the time since the last input event
  (`CGEventSource`); it never reads keys, clicks or page content, and needs no macOS permission.
- **Grant review:** grants are reviewed about twice a week (section 7).
- **Sub-agents:** inherit the parent's rights; role caps limit tool names only.
- **Boundary eligibility:** a project whose trusted commands nono cannot mediate is ineligible for
  the boundary until those commands are removed, mediated, or replaced by an app-owned tool.

## 5. Current state (2026-12-25)

| | Codex | Claude | Antigravity (ACP) |
| --- | --- | --- | --- |
| Enforcement for eligible restricted chats | External boundary (`nono`, channel 1+2); native sandbox fallback when ineligible | External boundary (`nono`, channel 1+2) + role command hook; CLI Seatbelt sandbox fallback when ineligible or during 5-min OAuth window | External boundary (`nono`, channel 1+2) in dedicated per-chat worker + `ACPIntegration.decide`; primary ACP process fallback when ineligible |
| Prompts for commands | None under boundary (`externalSandbox`, `approvalPolicy: never`) | Under boundary: none except role ask list (hook and card, reason `roleAsk`; other commands `boundary`). Fallback: `AgentCommandPolicy.decideBash` (matrix below) | Under boundary: none except role ask list (`askList`); inside-boundary allowed (`boundary`), deny list / outside roots rejected (`denyList` / `outsideBoundary`). Unattended turns refuse ask list (`unattended`) |
| File tools | Share session union (access-set paths writable to them) | Answered by roots in `permission()` (inner check); outside path denied without prompt (`outsideBoundary`; names the settings proposal, or for a write to `/tmp`, `/private/tmp` or `/var/tmp` the real path of the chat's temporary folder); closed `.env*` files denied (`secretEnvFile`); own proposal folder allowed directly | Controlled by `nono` boundary + `ACPIntegration.decide` (`outsideBoundary` for writes outside roots/inbox) |
| Leaving the sandbox | Not possible; mediated `pgrep`, `codesign`/`security`, `gh`, `git` (by access set) and relay tools only | Under boundary: not possible (`dangerouslyDisableSandbox` changes nothing); same mediated commands. Fallback: flag + trusted command; Keychain items not enforced | Under boundary: not possible; same mediated commands (`security find-identity` reaches `nono` under boundary) and relay tools only |
| App-owned tools (channel 3, unified via `SwitchboardMCPServers`) | Behind relay under boundary: `switchboard_browser`, `switchboard_user_chrome` (with grant), `switchboard_mail` (with mail add-on), `switchboard_chats` (always-on chat/handoff/plan/backlog tools, `Developer`/`Operator`-only `--app-state`, `Operator`-only `--schedule-control` `create_scheduled_job`/`update_scheduled_job`, coordinator-only `--chat-archive` `archive_chat`/`unarchive_chat`, `project_diagnostics`, `app_log`, `request_app_restart`, ephemeral `review_plan`) | Same channel 3 servers behind relay under boundary (direct on fallback; legacy `--chrome` / `claude-in-chrome` removed Wave 4A-1). Project `.mcp.json` servers run inside boundary | Same channel 3 servers behind relay under boundary (direct on primary/Operator; `--max-observation-bytes 9000` on chats & user Chrome). Approved project `.mcp.json` servers (`stdio`/`http`) run inside boundary |
| Access requests (channel 4) | Per-chat `$SWITCHBOARD_SETTINGS_PROPOSALS` folder under boundary (thread ID or `codex-<uuid>` mapped in `settings-proposals-authors.json`); native path has none | Per-chat `$SWITCHBOARD_SETTINGS_PROPOSALS` folder (session ID) under boundary and CLI sandbox | Per-chat `$SWITCHBOARD_SETTINGS_PROPOSALS` folder under boundary (`AgentAutonomy` + `SettingsProposalInbox` via `_meta.antigravity.systemPrompt.append` + resumed `<switchboard-instructions>`) |
| Request card & continuation | Author comes from folder (`SettingsProposalInbox.load`), never agent-written `chat`. Known author gets in-chat card (Mac & Web); Apply/Reject removes file and queues one fixed continuation. Unusable/no-op files queue `SettingsProposalOutcome.unusable` (rate-limited). `SettingsProposalBoundary` warns on no-effect `addCommands` | Same (shared `DeskModel+SettingsProposals.swift`) | Same (shared `DeskModel+SettingsProposals.swift`) |
| Credentials | `CODEX_HOME/auth.json` inside provider home | Profile Keychain item read by app outside; bare token sent on stdin line 1 to zsh launcher -> fd 3; `CLAUDE_CODE_OAUTH_SCOPES` preserved. Worker replaced when `<10 min` remain; falls back to CLI sandbox within 5 min of expiry so CLI renews Keychain | Dedicated `Switchboard/antigravity/` (`--gemini-dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true`); file token inside provider home; macOS login Keychain and `~/.gemini` untouched |
| Ineligible cases | Operator, no network without `modelDomains`, command sandbox off, helper unverified, unrunnable trusted command (`ps` and `sysctl -n` exempt): native sandbox + visible RU/EN notice once per worker | Codex's cases + missing/expiring token; command sandbox off shows notice | Command sandbox off, unrunnable trusted command, missing helper, rollback switch: primary ACP process + visible RU/EN notice; Reader & Editor refused (`unsupportedPermissions`) |
| Revocation | Changed `plan.authority` / scope replaces worker on next send (`ProcessGroupTerminator`) | Changed `plan.authority` / launch replaces process group + separate-group descendants (`ProcessGroupTerminator`, SIGTERM 3 s -> SIGKILL), stops relay, deletes worker folder | Changed `plan.authority` / scope stops worker tree (`ProcessGroupTerminator`), deletes worker folder, starts new worker and resumes session |

### Fail-closed shell decision matrix (`AgentCommandPolicy.decideBash`)

| Mode | Role | Interactive | Headless / unattended (`scheduled` or `approvals == .never`) |
| --- | --- | --- | --- |
| `nono` (`externalBoundary`) | Reader, Editor | `deny` (`shellOff`) | `deny` (`shellOff`) |
| `nono` (`externalBoundary`) | Developer | `allow` (`boundary`), deny-list `deny` (mediated `security` reaches `nono`), ask-list `ask` (Claude `roleAsk`, ACP `askList`; except safe `rm`, for Claude also `"$TMPDIR/<path>"`) | `allow` (`boundary`), deny-list `deny`, ask-list `deny` (Claude `roleAsk`, ACP `askList`) |
| `nono` (`externalBoundary`) | Routine operator (`enforcesAuditRoles == true`) | `allow` (`boundary`), deny-list and root removal `deny` (`denyList`), ask-list of a custom role `deny` (Claude `roleAsk`, ACP `askList`) | Same |
| `5-min OAuth fallback` (`oauthFallback`, CLI Seatbelt) | Developer | Sandboxed `allow` (`sandboxed`); unsandboxed trusted `allow` (`trusted`); unsandboxed untrusted `ask`; all `security` `deny` (no `nono` exemption); ask-list `ask` | Sandboxed `allow` (`sandboxed`); unsandboxed trusted `allow` (`trusted`); unsandboxed untrusted `deny` (`disableSandboxRequested:<reason>`); all `security` `deny`; ask-list `deny` — strictly fail-closed |
| `5-min OAuth fallback` (`oauthFallback`, CLI Seatbelt) | Routine operator (`enforcesAuditRoles == true`) | Same as headless: strictly fail-closed | Same: strictly fail-closed |
| `noBoundary` (sandbox off) | Developer | Deny-list `deny`, ask-list `ask`, otherwise `ask` (`noSandbox`) | `deny` (`unattended` / `denyList` / `askList`) |
| `noBoundary` | Operator | `allow` (`unrestricted`) | `allow` (`unrestricted`) |

Without the boundary, a Claude command that asks to leave the sandbox and is also on the ask list asks about leaving the
sandbox, the wider question, even when a trusted prefix matches (`disableSandboxRequested:askList`, no answer for the turn).

`roleAsk` soak cutoff: 2026-12-25. Before it, ledger rows of ask-list commands under the boundary say `boundary` and no card
was shown. Count `roleAsk` rows only from that date.

Injectable OAuth token test seam: `ClaudeBoundaryToken.resolve(_:now:minimumLifetime:)` and
`ClaudeBoundaryToken.source(_:now:minimumLifetime:)` enable deterministic testing of `.valid`,
`.expiring`, and `.missing` states without touching Keychain.

### Active boundary, mediation & channel 3 controls

- **Emergency rollback switches (retained until 7-day Wave 7 soak completes, Wave 4A-4):**
  - `defaults write local.daniil.switchboard ClaudeExternalBoundaryOff -bool YES` (+ restart)
  - `defaults write local.daniil.switchboard AntigravityExternalBoundaryOff -bool YES` (+ restart)
  - `defaults write local.daniil.switchboard ExternalBoundaryGitNarrowingOff -bool YES` (next planned process)
- **Mediated `git`, `gh`, `security` (channel 2):** the names are listed once, in
  `ExternalSandboxPlanner.mediatedCommandNames` (`codesign`, `security`, `git`, `gh`, `pgrep`).
  - `git` uses `resolveGit` (Homebrew git, else `xcrun --find git`). Local sandbox has no Keychain or
    network (`GIT_ALLOW_PROTOCOL=file`, `GIT_PAGER=cat`, `PAGER=cat`, `GIT_EDITOR=true|false|:`).
    Keychain + HTTPS network intercept applies only to `push`, `fetch`, `ls-remote` (bare or after
    `-C <granted-root>`), pinned to `credential.https://github.com.helper=osxkeychain`, stripping
    caller `GIT_*` and disabling hooks/fsmonitor/askPass. `pull`, `credential`, and
    `hash-object [--stdin | -w --stdin]` are refused with route text. `clone` gets HTTPS without
    Keychain.
  - `gh` carries an argument allow-list (default deny), strips `GH_*`/`GIT_*`, reads `~/.config/gh`
    read-only only when `hosts.yml` has no plain-text `oauth_token`, chains `gh -> git` (`from.gh`),
    and may exec `/usr/bin/security` in its own sandbox for go-keyring.
  - `security` is mediated when `apple-signing` is enabled (`find-identity …`) or `Project.keychainItems`
    is non-empty (exact `find-generic-password -s S [-a A] -w` forms). Under `nono`, bare unquoted
    `security find-identity` and listed item reads pass the role hook so `nono` enforces the exact
    policy.
- **Env files, Docker, browsers, attachments, XDG, missing roots, skills (channel 1):**
  - `.env` and `.env.<suffix>` are denied across all granted roots via anchored Seatbelt regexes in
    `unsafe_macos_seatbelt_rules` (both session and mediated command sandboxes); `.env.example`,
    `.env.sample`, `.env.template` stay open; Developer reads project-local `.env`, `.env.local`,
    `.env.development*`, `.env.test*` unless disabled per project. Under the boundary Claude's CLI gets no static `.env` rules
    in that case, because its rules cannot express "only this folder": `permission()` (`closesEnvFile`) and Seatbelt decide.
    The CLI may allow a `Read` inside the project without asking the app, so Seatbelt is the real barrier. Seatbelt
    does not tell `node_modules` of the project apart; only the file tools close it.
  - The Hugging Face token files are closed by literal Seatbelt rules in the session and in every mediated command
    when a grant contains them (`deniedSecretFiles`, part of `plan.authority`).
  - `docker` access set opens only the resolved daemon socket (`--allow-unix-socket` +
    `--bypass-protection`) and isolates `DOCKER_CONFIG` to an empty worker temp dir.
  - `browsers` access set appends Chromium `MachPortRendezvousServer` `mach-register` rule under `nono`.
  - Attachment read parity grants read-only access to `dropped-files` and `mobile-photos` (never app
    data root).
  - XDG isolation sets `XDG_CONFIG_HOME`/`XDG_STATE_HOME` for `nono` and unsets them inside the
    provider via `/usr/bin/env -u ...`.
  - Missing explicit folders are omitted from `nono` (never widened to parent) and diagnosed in chat.
  - `ProjectSkills` links validated project skills (filtered by `ProjectSkills.descriptiveKeys`)
    from an app-owned read-only link folder.
  - Codex under `nono` passes `-c allow_login_shell=false` with clean base PATH so shims stay first.
- **Network allow-list & proxy credentials (`nono 0.83.0`):**
  - `Editor` (without network) is eligible for `nono` whenever the adapter supplies `modelDomains`
    (`api.anthropic.com`; `api.openai.com`/`chatgpt.com`/`auth.openai.com`; `*.googleapis.com`) and
    ignores `Project.allowedDomains`.
  - `Developer`/`Routine operator` with non-empty `Project.allowedDomains` restrict outbound network
    to `modelDomains + allowedDomains` (and pin mediated `git` intercept to `github.com`). Standalone
    `!appServers` callers (such as `OverviewActionScript`) apply `AllowedDomainRule.usable(allowedDomains)`
    directly and fail closed with `.invalidAllowedDomains` if no valid hostnames remain.
  - `Project.proxyCredentials` injects phantom tokens in `envVar` and real Keychain secrets via
    `nono`'s host-side proxy (`--trust-proxy-ca` only when configured), never for Reader/Editor.
- **Grant provenance & teardown:** `GrantOrigin` (`Project.grantOrigins`) records `addedAt`,
  `source`, optional `chatID` and `reason` (metadata only, invariant 1), shown in Project Settings
  and audited by `access-review`. `ProcessGroupTerminator` snapshots and terminates both the worker
  process group and separate-group descendants (verifying start times before `SIGKILL`).
- **Channel 3 tools:**
  - `project_diagnostics` supports `preflight` (`load` + `heavy_tasks`), `all`, `load`, `heavy_tasks`,
    and `app` (`<= 8 000` bytes). `app_log` and `request_app_restart` reach projects containing the
    running app bundle or verified linked git worktrees of that repository.
  - `switchboard_user_chrome` (ext rev 5 / runtime rev 8): per-chat tab leases, visual indicators,
    sensitive-field blocks, chunked project-local `upload` (`O_NOFOLLOW`, `<= 15 MiB`), per-chat
    scoped `actionId` (`act_<32hex>`), `observationRequired` fence after `unknown` outcomes,
    `controlsOnly` (up to 800 controls), inline combobox options, and typed ref-only `batch` (1–15
    steps, fail-fast without replay). Shared RU/EN guidance in `BrowserGuidance.userChrome`.
  - `switchboard_mail` (`MailRuntime/server.py`): attached when `connectors != .off` and mail is
    enabled (never for the coordinator; `Switchboard.Mail.v1` in Keychain, served over owner-only `0600` socket + per-chat
    capability file). Read tools run silently; `mail_draft`/`mail_send` (`--allow-writes`) require
    an interactive `PendingAction` approval card (`connectorWrite` in ledger, a real decision; rows until 2026-12-25 were
    wrongly marked audit).
  - `verify-project.py`: `submit-files` runs index-free (`GIT_OPTIONAL_LOCKS=0`), rejects secrets/
    `docs/`/build artifacts; `confirm-live` auto-assembles `live-evidence.json` via `libproc` and
    mediated `codesign --verify --deep --strict`, enforcing `restart_pending == false`, matching
    `install_lease`, and `process_started_at >= install_lease.installed_at`. The app writes the number
    of heavy jobs (a count, no commands) to `host-directives.json`, because `ps` cannot run there.
- **Running build check (app-owned message, 2026-12-23, `RunningBuild.swift`, `RunningBuildMonitor.swift`):** in the
  project that builds the running app (the condition of `request_app_restart`), the app compares its own build with
  `main` by read-only git and may queue one fixed RU/EN continuation to the chat that moved `main`. It belongs to
  channel 3: the app acts on its own state, and the message reaches the chat like the queue wake
  (`VerificationQueueObserver.deliverWake`, saved before it is sent). It gives no tool, right or approval
  (invariants 1 and 5); the only variable part is a commit identifier from git. At most one message per chat per `main`
  tip, never after a stopped or failed turn (invariant 13), during a pending restart, queue work or the chat's own work.
  The chat comes from the queue's publication record, or from being the only working chat that can commit in the project;
  otherwise only the sidebar shows the state. The app never builds, installs or restarts because of this check.
  Accepted limits: `status.json` is agent-writable, so a forged record can cost another chat of the same project one
  such message per tip; a commit the user makes by hand while exactly one chat works is credited to that chat, and the
  message tells it to do nothing then.
- **Modular prompt delivery (`AgentAutonomy`):** compact core + capability-gated addenda
  (`heavyWork`, `browsers`, granular `switchboardTools`, 2-line boundary hint), synced with
  `AntigravityToolGuidance` and `SettingsProposalInbox.instructions(shellEnabled:)`.

### Plan cross-review

An explicit `/cross-review`, `/project:cross-review`, or `$cross-review` command (including
`--resume`), or an agent-initiated `start_cross_review` call (channel 3 `--cross-review-inbox`,
outside every agent sandbox; user decision 2026-12-21, consumed once before queueing a standard
`/cross-review` turn on clean completion, invariant 13), in an interactive Antigravity, Claude, or
Codex chat authorizes that run to call the fixed channel 3 `review_plan` tool. Its ephemeral
exchange folder stays outside project grants;
arguments carry only bounded text, round number, optional typed `summary`/`feedback_summary`
(`<= 600` B), and optional `reviewer`/`effort` (locked when set by CLI flags; unknown targets fail
closed). Submission/status return immediately (`wakeup: true`) and
Switchboard queues one idempotent app-owned wakeup per completed/failed round (invariant 13),
mirroring bounded state into `cross-reviews/<chatID>/<reviewID>` (`0700`) and `Chat.crossReview`.
The reviewer runs isolated with tools disabled and no automatic access to chat history, files, or
credentials. Any Claude, Codex, or Antigravity model can review on explicit request (Antigravity since
the user decision 2026-12-23). The Antigravity CLI has no flag that disables tools, so
`ACPGenerationRunner` runs `planReviewV1` one-shot in the same `nono` worker as `turnProgressV1`, stops
on the first tool call or permission request, and offers no review without the boundary
(`AntigravityExternalBoundaryOff`). Stopping, failing, finishing, or resetting immediately revokes `review_plan`. Scheduled
turns receive no review grant.

### ACP agent: Antigravity

- **Dedicated profile (`AntigravityProfile`):** `~/Library/Application Support/Switchboard/antigravity/`
  via `--gemini-dir <home>/.gemini` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true`; pinned binary archive
  verified by SHA-256 (`BinaryArchiveInstaller`); inherited `AGY_*`/`GEMINI_*`/`GOOGLE_*` stripped;
  self-update off.
- **External boundary (`nono`):** eligible Developer and Routine operator chats run in dedicated
  per-chat `nono` workers (same `ExternalSandboxPlanner` policy as Codex and Claude; `--sandbox` not
  passed inside `nono`, invariant 8). `ACPIntegration.decide` enforces `denyList` (with mediated
  `security find-identity` and Keychain-item exemptions), `askList`, and `outsideBoundary`, allowing
  ordinary inside-boundary requests with `allow_once` (`boundary`). On `reject_once`, `ACPIntegration`
  surfaces Antigravity 1.5.26's silent `end_turn` cancellation as `.failed` (`stopReason: .refusal`)
  with RU/EN explanation.
- **Scheduled jobs & Routine operator:** Antigravity declares `scheduledExecution` and
  `enforcesAuditRoles` (when boundary is active), running `Routine operator` as written (`running`)
  and refusing ask-list/unattended actions (`unattended`, never `allow_always`). Scheduled runs
  outside the boundary (and not Operator) refuse every permission request (`unattended`, invariant 9).
  Quota admission checks `"Gemini Models"` in `usage --json` (`ScheduledLimitPolicy.antigravity`).
- **Operator:** accepted on the primary ACP process without `nono`; `ACPIntegration.decide` answers
  `session/request_permission` with `allow_once` (`unrestrictedRole`, never `allow_always`, never
  `--dangerously-skip-permissions`).
- **Elicitation & live turn progress:** interactive attended turns answer `elicitation/create`
  (`.form`/`.link`, failing closed on non-HTTPS/unknown schemas); unattended turns decline
  (`unattended`). `turnProgressV1` (`ACPGenerationRunner`, shared with `planReviewV1`) summarizes long turns inside a read-only,
  shell-off, network-restricted `nono` worker (`0o700` `.turn-progress-workspace`) and fails closed
  on any tool call or permission request.
- **Roles:** Developer, Routine operator, and Operator are accepted; Reader and Editor stay refused
  (`unsupportedPermissions`) while fallback paths remain outside the boundary.

### Known gaps

Check this list before treating a failure as a new defect.

- **Claude 5-minute OAuth fallback window:** the CLI cannot refresh its fd-3 token inside `nono`;
  within ~5 minutes of expiry a new launch falls back to the CLI Seatbelt sandbox so the CLI renews
  the Keychain item itself (CoreSimulator and other Mach services stay closed there, and a boundary
  turn longer than remaining token lifetime ends with an authentication error).
- **Claude CLI built-in plugins:** CLI plugins (e.g. `cc-plugin-privacy`) can refuse calls before
  Switchboard is asked (`Permission to use <tool> denied by plugin <name>`). None of the four
  channels controls them (Operator included); the adapter displays a RU/EN warning notice.
- **Pipes between two mediated commands hang (`nono 0.81.0`–`0.83.0` defect):** `recv_fd_via_socket`
  on macOS lacks `FD_CLOEXEC`, so concurrent mediated children inherit each other's pipe FDs and hang
  waiting for EOF (`git diff | git apply`, `git show | git hash-object --stdin`, `gh`/`security`
  pipes). Mitigation refuses `git hash-object [--stdin | -w --stdin]` with file-route text; other
  stdin-reading mediated pipelines still hang if fed by another mediated command. Plain-writer to
  mediated-reader and mediated-writer to plain-reader work.
- **`gh` mediated sandbox residual risk (`gh` gap):** `gh`'s sandbox holds Keychain read and may
  exec `/usr/bin/security` for go-keyring, and `gh api`/`release upload` can upload readable files.
  `gh auth token`, `gh extension`, `gh alias`, and leading `-R` before subcommand stay refused.
  Moving `gh` to a proxy credential requires trusting nono's CA for Go (deferred by user decision).
- **Mediated `git` residual limitations:** `git -C <path>/ push` (trailing slash), relative `-C`,
  `git remote update`, `git submodule update`, local `git fetch ../repo` (file transport),
  `git worktree add ../sibling`, and LFS uploads on push fail or lack network; non-`github.com`
  remotes receive no Keychain password; `GIT_SEQUENCE_EDITOR=sed` fails (use `:` or `true`).
  Repository-controlled `http.sslCAInfo`/`http.curloptResolve` residual accepted by user decision.
- **Env files on fallback paths & git:** Codex's native sandbox (`workspaceWrite`/`readOnly`) cannot
  deny `.env` inside a root (migrating native Codex to 0.171 experimental `permissions` profiles
  remains pending). Claude's CLI-sandbox fallback closes `.env*` to Bash (including dev env files).
  Under `nono`, tracked or untracked unignored `.env` files cause `git add -A` / checkout / stash
  to fail with EPERM, and tools writing `.env` (`vercel env pull`) fail.
- **Hugging Face tokens on fallback paths:** the token files are closed only under `nono`, not on Claude's CLI-sandbox and
  Codex's native fallbacks. A token in another place (`HF_HOME`, `HF_TOKEN`) is not covered.
- **Ask list on Claude's CLI-sandbox fallback:** a sandboxed ask-list command is asked by the hook, but
  `permission()` can still answer it as `sandboxed`; the matrix above describes the policy, not this path.
- **Shell keywords hide a command from the role lists:** `do rm -rf /`, `then sudo ...` inside a loop or a condition do not
  match the deny list, the ask list or the root removal rule, because the parser keeps the keyword as the command name.
  The boundary still limits what such a command reaches.
- **Settings proposals from the coordinator:** an applied proposal (folder, Keychain item) changes the project for its other
  chats; the coordinator itself does not receive it.
- **Named Keychain items on fallback paths:** `Project.keychainItems` are enforced only under `nono`
  (not on Claude CLI-sandbox or Codex native fallbacks); scripts must call `security` by bare name
  (`/usr/bin/security` exits 127 under `nono`).
- **Docker `DOCKER_CONFIG` on Claude fallback:** Claude's native CLI sandbox does not set
  `DOCKER_CONFIG` to an empty temp dir (unlike `nono`).
- **Under `nono` host commands:** `ps` (setuid) and `log show` cannot run; use `project_diagnostics`
  and `app_log`. `scripts/request-app-restart.sh` and `scripts/prepare-nono.py` must run outside the
  boundary. A new Codex thread has no thread ID until resumed, so its first-turn diagnostics-only
  `request_app_restart` restarts without continuation.
- **Refusal texts without route hints:** Codex protocol decisions (`decline`/`cancel`), engine
  refusals under `approvalPolicy: never`, nono OS refusals, and Claude `outsideRoots` (CLI-sandbox),
  `network`, `connectorScope`, `turnEnded`, `unsupportedTool`, `notOwnSubagent` carry no custom
  route text (covered by `AgentAutonomy`).
- **ACP unprompted actions:** outside `nono` (Operator/fallback), an action the ACP agent does not
  ask about via `session/request_permission` is not seen by Switchboard.
- **Open live verification items:**
  - `switchboard_user_chrome` extension rev 5 / runtime rev 8 (`batch`, `controlsOnly`, `upload`
    with `fileChooserOpened`) live check after reloading extension in `chrome://extensions`.
  - Scheduled Antigravity run in UI, ACP scope replacement / fallback notice / mediated `git push`
    & `gh`, and `switchboard_user_chrome` in Antigravity.
  - Codex live check for an ineligible project's unrunnable-command fallback notice.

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
`removeKeychainItems`), one rule per file, and are recorded in `docs/access-reviews.md`.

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
| Trusted-command matcher & Bash matrix | `Sources/ContextCore/AgentCommandPolicy.swift` |
| External boundary: helper check, planner, policy, launch, teardown | `Sources/ContextCore/ExternalSandbox.swift`, `NonoRuntime/`, `scripts/prepare-nono.py` |
| Relay for app-owned MCP servers | `SandboxRuntime/`, `Sources/ContextCore/SwitchboardMCPServers.swift` |
| Codex wiring | `Sources/CodexAdapter/CodexIntegration.swift` (`boundary`), `CodexClient.swift`, `CodexConnection.swift`, `CodexConfiguration.swift` |
| Claude wiring | `Sources/ClaudeAdapter/ClaudePermissions.swift` (`ClaudeLaunchPolicy`), `ClaudeIntegration.swift` (`permission()`, `hook()`), `ClaudeBoundary.swift` |
| Antigravity (ACP) wiring | `Sources/ACPAdapter/ACPIntegration.swift` (`decide`), `AntigravityProfile.swift`, `ACPGeneration.swift` |
| App-owned tools | `ChatDirectoryRuntime/` (`server.py`, `_common.py`, `chats.py`, `jobs.py`, `projects.py`, `usage.py`, `ledger.py`, `host_tools.py`, `handoff.py`, `backlog.py`; gates `ChatDirectory.appStateAllowed` and `ChatDirectory.hostApplication`, restart continuation `AppRestart.swift`, Antigravity cheat sheet `AntigravityToolGuidance.swift`), `BrowserRuntime/` (parked tabs: `assist.py`, `Sources/ContextCore/BrowserAssist.swift`, `Sources/ContextDesk/BrowserAssistCenter.swift`), `UserChromeRuntime/`, `MailRuntime/` |
| Project card actions | `Sources/ContextCore/OverviewAction.swift`, `OverviewActionScript.swift`, `Sources/ContextDesk/OverviewActionCenter.swift`, `runRemoteControl` in `DeskModel+RemoteCommands.swift` |
| Overview coordinator | `Sources/ContextDesk/OverviewCoordinator.swift`, `DeskModel+BackgroundChats.swift`, `ChatArchiveHandling.swift`, `ChatArchiveRequests.swift`, `ChatDirectoryRuntime/archive.py`, `CoordinatorNote` in `Sources/AgentContract/AgentValues.swift` |
| Settings proposals | `Sources/ContextCore/SettingsProposals.swift` (inbox, shared instructions, `SettingsProposalOutcome`), `Sources/ContextCore/SettingsProposalBoundary.swift`, `Sources/ContextDesk/SettingsProposalView.swift`, `Sources/ContextDesk/DeskModel+SettingsProposals.swift` |
| Settings UI | `Sources/ContextDesk/ProjectSettingsView.swift`, `ProjectPermissionsView.swift`, `SharedRootsSettings.swift` |
| Ledger and review | `Sources/ContextCore/CapabilityLedger.swift`, `Sources/AgentContract/AgentRuntimeEvents.swift`, `.agents/skills/access-review/` |
| Agent-facing instructions and refusal texts | `Sources/ContextCore/AgentAutonomy.swift`, `Sources/ContextCore/BrowserGuidance.swift`, `sandboxCommandInstructions` in `ClaudeIntegration.swift`, `boundaryCommandInstructions` and refusal texts in `ClaudeBoundary.swift` |
| Build under the boundary | `scripts/swift-task.py` (`SWITCHBOARD_EXTERNAL_SANDBOX`) |
| Skills in chats (user and project) | `Sources/ContextCore/ProjectSkills.swift`, `Sources/ClaudeAdapter/ClaudeSkills.swift`, `CodexClient.swift` (`refreshProjectSkills`) |
