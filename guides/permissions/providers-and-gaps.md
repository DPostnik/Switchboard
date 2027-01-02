# Providers, shell matrix, known gaps & code map

Companion guide to [`PERMISSIONS.md`](../../PERMISSIONS.md) (§4, §5, §8). State described: 2027-01-02.

## Provider comparison

| | Codex | Claude | Antigravity (ACP) |
| --- | --- | --- | --- |
| Enforcement for eligible restricted chats | External boundary (`nono`, channel 1+2); native sandbox fallback when ineligible | External boundary (`nono`, channel 1+2) + role command hook; CLI Seatbelt sandbox fallback when ineligible or during 5-min OAuth window | External boundary (`nono`, channel 1+2) in dedicated per-chat worker + `ACPIntegration.decide`; primary ACP process fallback when ineligible |
| Prompts for commands | None under boundary (`externalSandbox`, `approvalPolicy: never`) | Under boundary: none except role ask list (hook and card, reason `roleAsk`; other commands `boundary`). Fallback: `AgentCommandPolicy.decideBash` (matrix below) | Under boundary: none except role ask list (`askList`); inside-boundary allowed (`boundary`), deny list / outside roots rejected (`denyList` / `outsideBoundary`). Unattended turns refuse ask list (`unattended`) |
| File tools | Share session union (access-set paths writable to them) | Answered by roots in `permission()` (inner check); outside path denied without prompt (`outsideBoundary`; names settings proposal, or for writes to `/tmp`, `/private/tmp`, `/var/tmp` the real path of the chat's temporary folder); closed `.env*` files denied (`secretEnvFile`); own proposal folder allowed directly | Controlled by `nono` boundary + `ACPIntegration.decide` (`outsideBoundary` for writes outside roots/inbox) |
| Leaving the sandbox | Not possible; mediated `pgrep`, `codesign`/`security`, `gh`, `git` (by access set) and relay tools only | Under boundary: not possible (`dangerouslyDisableSandbox` changes nothing); same mediated commands. Fallback: flag + trusted command; Keychain items not enforced | Under boundary: not possible; same mediated commands (`security find-identity` reaches `nono` under boundary) and relay tools only |
| App-owned tools (channel 3, unified via `SwitchboardMCPServers`) | Behind relay under boundary: `switchboard_browser`, `switchboard_user_chrome` (with grant), `switchboard_mail` (with mail add-on), `switchboard_chats` (see [`channel3-tools.md`](channel3-tools.md)) | Same channel 3 servers behind relay under boundary (direct on fallback; legacy `--chrome` / `claude-in-chrome` removed Wave 4A-1). Project `.mcp.json` servers run inside boundary | Same channel 3 servers behind relay under boundary (direct on primary/Operator; `--max-observation-bytes 9000` on chats & user Chrome). Approved project `.mcp.json` servers (`stdio`/`http`) run inside boundary |
| Access requests (channel 4) | Per-chat `$SWITCHBOARD_SETTINGS_PROPOSALS` folder under boundary (thread ID or `codex-<uuid>` mapped in `settings-proposals-authors.json`); native path has none | Per-chat `$SWITCHBOARD_SETTINGS_PROPOSALS` folder (session ID) under boundary and CLI sandbox | Per-chat `$SWITCHBOARD_SETTINGS_PROPOSALS` folder under boundary (`AgentAutonomy` + `SettingsProposalInbox` via `_meta.antigravity.systemPrompt.append` + resumed `<switchboard-instructions>`) |
| Request card & continuation | Author comes from folder (`SettingsProposalInbox.load`), never agent-written `chat`. Known author gets in-chat card (Mac & Web); Apply/Reject removes file and queues one fixed continuation. Unusable/no-op files queue `SettingsProposalOutcome.unusable` (rate-limited). `SettingsProposalBoundary` warns on no-effect `addCommands` | Same (`WorkspaceModel+SettingsProposals.swift`) | Same (`WorkspaceModel+SettingsProposals.swift`) |
| Credentials | `CODEX_HOME/auth.json` inside provider home (CLI refreshes in-place inside boundary) | Profile Keychain item read by app outside; bare token sent on stdin line 1 to zsh launcher -> fd 3; `CLAUDE_CODE_OAUTH_SCOPES` preserved. Interactive worker replaced when `<10 min` remain (falls back to CLI sandbox within 5 min of expiry so CLI renews Keychain). `ClaudeCodingWorkerRunner` checks `remainingLifetime > max(10 min, timeoutSeconds + 5 min)` before launch and proactively refreshes `ClaudeHome` Keychain on the host (`platform.claude.com/v1/oauth/token`, atomic `/usr/bin/security -i` update, zero `~/.claude` mutation, serialized per home, single attempt, zero secret logging); if refresh fails, refuses launch early with `.authError` before spawning CLI | Dedicated `Switchboard/antigravity/` (`--gemini-dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true`); file token inside provider home; macOS login Keychain and `~/.gemini` untouched |
| Ineligible cases | Operator, no network without `modelDomains`, command sandbox off, helper unverified, unrunnable trusted command (`ps` and `sysctl -n` exempt): native sandbox + visible RU/EN notice once per worker | Codex's cases + missing/expiring token; command sandbox off shows notice | Command sandbox off, unrunnable trusted command, missing helper, rollback switch: primary ACP process + visible RU/EN notice for roles with a shell and prompts; `Reader` and every other role of `ACPIntegration.requiresBoundary` fail (`notSent`), never on the primary process; Editor refused (`unsupportedPermissions`) |
| Revocation | Changed `plan.authority` / scope replaces worker on next send (`ProcessGroupTerminator`) | Changed `plan.authority` / launch replaces process group + separate-group descendants (`ProcessGroupTerminator`, SIGTERM 3 s -> SIGKILL), stops relay, deletes worker folder | Changed `plan.authority` / scope stops worker tree (`ProcessGroupTerminator`), deletes worker folder, starts new worker and resumes session |

## Fail-closed shell decision matrix (`AgentCommandPolicy.decideBash`)

| Mode | Role | Interactive | Headless / unattended (`scheduled` or `approvals == .never`) |
| --- | --- | --- | --- |
| `nono` (`externalBoundary`) | Reader, Editor | `deny` (`shellOff`) | `deny` (`shellOff`) |
| `nono` (`externalBoundary`) | Developer | `allow` (`boundary`), deny-list `deny` (mediated `security` reaches `nono`), ask-list `ask` (Claude `roleAsk`, ACP `askList`; except safe `rm`, for Claude also `"$TMPDIR/<path>"`; see "Safe `rm`" below) | `allow` (`boundary`), deny-list `deny`, ask-list `deny` (Claude `roleAsk`, ACP `askList`) |
| `nono` (`externalBoundary`) | Routine operator (`enforcesAuditRoles == true`) | `allow` (`boundary`), deny-list and root removal `deny` (`denyList`), ask-list of a custom role `deny` (Claude `roleAsk`, ACP `askList`) | Same |
| `5-min OAuth fallback` (`oauthFallback`, CLI Seatbelt) | Developer | Sandboxed `allow` (`sandboxed`); unsandboxed trusted `allow` (`trusted`); unsandboxed untrusted `ask`; all `security` `deny` (no `nono` exemption); ask-list `ask` | Sandboxed `allow` (`sandboxed`); unsandboxed trusted `allow` (`trusted`); unsandboxed untrusted `deny` (`disableSandboxRequested:<reason>`); all `security` `deny`; ask-list `deny` — strictly fail-closed |
| `5-min OAuth fallback` (`oauthFallback`, CLI Seatbelt) | Routine operator (`enforcesAuditRoles == true`) | Same as headless: strictly fail-closed | Same: strictly fail-closed |
| `noBoundary` (sandbox off) | Developer | Deny-list `deny`, ask-list `ask`, otherwise `ask` (`noSandbox`) | `deny` (`unattended` / `denyList` / `askList`) |
| `noBoundary` | Operator | `allow` (`unrestricted`) | `allow` (`unrestricted`) |

**Safe `rm` (2026-12-31).** An ask-list `rm` runs without a prompt only when every target is one of:

- a literal path in the project, a writable extra root or a temporary folder;
- `"$TMPDIR/<path>"` or `"$TMPDIR"/<path>` when the adapter names the folder (Claude under `nono`).
  Only the second form accepts a glob, only in the last component and only with a letter or digit
  (`*.log`; never `*`, `.*`, `..`);
- a variable of the same command (`"$W"`, `$W`, `"$W/<path>"`, `"$W"/<path>`; no globs). Every
  assignment is a statement of its own, the first one before the `rm`, not after `||`, to a literal
  temporary path, `"$TMPDIR/<path>"` or `$(mktemp -d [template | -t prefix])`.

Any other assignment or change of that variable anywhere in the command (`+=`, `unset`, `read`,
`for`, `printf -v`, `${W:=…}`), `eval`, `source` or `sh -c`, `..`, and substitutions in `rm`
arguments keep the prompt. So does `"$W/etc"`: with an empty `W` it names an existing top folder.
Quoted heredoc bodies are data. Commands after `do`, `then`, `else`, `if`, `while`, `{` and `!` are
matched against the deny, network and ask lists too; before, a loop body escaped them. Residual
risk: an unquoted `$T` from `mktemp -d` splits in bash if the system temporary path has a space.

The approval card and its explanation name the matched command (`AskListHit.fragment`, one line, at
most 160 characters), not only the rule.

Without the boundary, a Claude command that asks to leave the sandbox and is also on the ask list
asks about leaving the sandbox, the wider question, even when a trusted prefix matches
(`disableSandboxRequested:askList`, no answer for the turn).

`roleAsk` soak cutoff: **2026-12-25**. Before it, ledger rows of ask-list commands under the
boundary say `boundary` and no card was shown. Count `roleAsk` rows only from that date.

Injectable OAuth token test seam: `ClaudeBoundaryToken.resolve(_:now:minimumLifetime:)`,
`ClaudeBoundaryToken.requiredWorkerLifetime(timeoutSeconds:)`,
`ClaudeBoundaryToken.source(_:now:minimumLifetime:refresher:)`, and `ClaudeOAuthRefresher`
enable deterministic testing of `.valid`, `.expiring`, `.missing`, proactive host refresh,
and refresh failure states without touching Keychain or network.

## Approval metadata (`AgentApprovalMetadata`)

Every `.approval` interaction carries `approvalMetadata`: protocol fields and adapter state only, never localized
text, `reason`, `details` or an ACP `title`. An unknown value is nil, and nil means "not proven safe".

| Field | Claude | Antigravity (ACP) | Codex | Mail |
| --- | --- | --- | --- | --- |
| `toolName` | `tool_name` | Tool call `kind` (`other` when absent) | `commandExecution`, `fileChange`, `permissions`, `mcpElicitation` | `switchboard_mail.mail_<action>` |
| `capability` | From the tool name | From `kind` | From the request method | `connectorWrite` |
| `askReason` | Ledger reason (`roleAsk`, `disableSandboxRequested:…`) | `askList` or nil | nil (the request's `reason` is text) | `connectorWrite` |
| `executionMode` | `externalBoundary`; `oauthFallback` with the CLI sandbox; otherwise `noBoundary` | `externalBoundary` in a boundary worker, otherwise `noBoundary` | Same as ACP | `noBoundary` |
| `sandboxBypassRequested` | Bash: `dangerouslyDisableSandbox`; other tools `false`; nil without any sandbox | `true` outside the boundary | Commands: `true` outside the boundary; others nil | nil |
| `rawCommand` | Bash `command` | `rawInput` of `execute` only | `command` of a command request, not of `writeStdin` | nil |
| `authoritativeWorkingDirectory` | Session cwd | Session cwd | Request `cwd` (commands) | nil |
| `sessionTemporaryRoot` | Worker `tmp` under the boundary | Same | Same | nil |
| `mcpServer` | From `mcp__<server>__<tool>` | nil (ACP does not name it) | `serverName` | `switchboard_mail` |

`CoordinatorApprovalClassifier` reads this metadata. It returns `.red` (only the user answers) unless every
check proves its one class, Y1 `tempOrBuildCleanup`: under `nono`, a plain `rm` of literal absolute paths in
the worker's temporary folder, in the checkout's `.build`, `.swiftpm`, `node_modules`, `.next` or `.vite`, or
in the Antigravity session's `scratch`, without links, nested repositories, tracked or unignored files, or
another worktree. Nothing answers a request from this verdict yet.

## ACP agent: Antigravity

- **Dedicated profile (`AntigravityProfile`):** `~/Library/Application Support/Switchboard/antigravity/`
  via `--gemini-dir <home>/.gemini` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true`; pinned binary archive
  verified by SHA-256 (`BinaryArchiveInstaller`); inherited `AGY_*`/`GEMINI_*`/`GOOGLE_*` stripped;
  self-update off.
- **External boundary (`nono`):** eligible Developer and Routine operator chats run in dedicated
  per-chat `nono` workers (same `ExternalSandboxPlanner` policy as Codex and Claude; `--sandbox` not
  passed inside `nono`, invariant 8). `ACPIntegration.decide` enforces `denyList` (with mediated
  `security find-identity` and Keychain-item exemptions), `askList`, and `outsideBoundary`, allowing
  ordinary inside-boundary requests with `allow_once` (`boundary`). On `reject_once`, Antigravity
  1.5.26/1.6.2 cancels the cascade silently with `end_turn`; on interactive turns, `ACPIntegration`
  sends up to 2 bounded in-turn continuation prompts naming the refusal so the agent can explain or
  finish replying without retrying the refused action (never on scheduled/cancelled turns or repeated
  silent replies), and surfaces unrecovered silent refusals as `.failed` (`stopReason: .refusal`)
  with RU/EN explanation. Shell-off and read-only sessions also receive explicit role-limit guidance
  in `_meta.antigravity.systemPrompt.append`.
- **Scheduled jobs & Routine operator:** Antigravity declares `scheduledExecution` and
  `enforcesAuditRoles` (when boundary is active), running `Routine operator` as written (`running`)
  and refusing ask-list/unattended actions (`unattended`, never `allow_always`). Scheduled runs
  outside the boundary (and not Operator) refuse every permission request (`unattended`, invariant 9).
- **Scheduled connectors (2026-12-25):** `Routine operator` has `connectors: .off`, so a Claude run
  under the boundary passes `--strict-mcp-config`, omits `MCP_CONNECTION_NONBLOCKING=false` and does not
  load claude.ai connectors (about 95k context tokens); no provider gets `switchboard_mail`.
  `ManagedJob.allowRemoteConnectors` widens `.off` to `.read` (`ManagedJob.executionProfile`) when the
  role has network; Codex and Antigravity then get read-only mail only. Without the boundary an audit
  role still runs unrestricted (`effective`), connectors included.
  Quota admission checks `"Gemini Models"` in `usage --json` (`ScheduledLimitPolicy.antigravity`).
- **Operator:** accepted on the primary ACP process without `nono`; `ACPIntegration.decide` answers
  `session/request_permission` with `allow_once` (`unrestrictedRole`, never `allow_always`, never
  `--dangerously-skip-permissions`).
- **Elicitation & live turn progress:** interactive attended turns answer `elicitation/create`
  (`.form`/`.link`, failing closed on non-HTTPS/unknown schemas); unattended turns decline
  (`unattended`). `turnProgressV1` (`ACPGenerationRunner`, shared with `planReviewV1`) summarizes long
  turns inside a read-only, shell-off, network-restricted `nono` worker (`0o700`
  `.turn-progress-workspace`) and fails closed on any tool call or permission request.
- **Roles (2026-12-26):** Developer, Routine operator, Operator and, under the external boundary,
  Reader are accepted. Editor stays refused (`unsupportedPermissions`: no network).
  - Reader needs a `nono` worker. `ACPIntegration.requiresBoundary` (read-only files, shell off or
    `approvals == .never`, except the unrestricted role) makes `prepare` and `ensureTransport` fail with
    `notSent` when no boundary can be planned. There is no fallback to the primary process. With the
    rollback switch on, the role is refused up front.
  - Three layers hold it: `nono` grants the project read-only (plus `research/`), `denyShellExecution`
    closes shell executables ([`nono-mediation.md`](nono-mediation.md)), and `ACPIntegration.decide`
    refuses commands (`shellOff`) and writes outside `research/` (`outsideBoundary`), while allowing
    attached MCP server calls (`kind: "execute"` with structured `ServerName` + `ToolName`/`Uri` and
    no shell command field, verified live on Antigravity 1.6.2).
  - Only connectors stay an approximation for Reader; the coordinator's strict Reader has none.

## Provider, remote & surface decisions

- **Claude Bash sandbox decision:** the CLI's own `dangerouslyDisableSandbox` flag is the sandbox
  decision. No text heuristic (`runsSandboxed`) comes back.
- **Claude `AskUserQuestion` removed from restricted roles (D5, 2026-12-19):**
  `ClaudeLaunchPolicy.toolList(_:)` omits `AskUserQuestion` for all restricted roles (interactive and
  headless/scheduled); `can_use_tool` denies it with `unsupportedTool`. Clarifying questions use
  plain text in chat per `AgentAutonomy`.
- **Legacy `AccessMode` adapter overloads removed (Wave 4A-3, 2026-12-19):** `AgentClient`,
  `CodexClient`, and `ClaudeIntegration` accept only resolved `AgentPermissionProfile`; `AccessMode`
  remains decode-only in `Models.swift`/`AgentRoles.swift`.
- **Remote role choice & approval scopes (2026-12-01, extended 2026-12-20, 2026-12-29):** from Switchboard Web
  (single authenticated owner), the user may assign any desktop composer role (Operator included) to
  a chat from its next message, and may choose desktop approval scopes (`Allow for this turn`,
  `Allow in this chat`) only when the provider offered them (re-verified on the Mac). In regular chat
  composers, new chats, `/handoff-plan` steps, and staged handoff cards, the authenticated owner on
  Switchboard Web may freely toggle `My Chrome` (`userChrome`) and `Mail and connectors` (`mail`)
  just like on macOS (validated against `RoleAddOn.allCases`; strict Reader chats receive none;
  unknown IDs fail closed). Scheduled jobs stay within the project's job role; unknown role IDs fail closed.
- **Direct-only confirmation gate for dangerous Web actions (2026-12-30):** dangerous actions from
  Switchboard Web work only over the Direct Tailscale transport behind a paired Web session
  (`sb_direct_session` cookie + `X-Switchboard-Origin-Token` + matching `Host`), never over Supabase.
  The host issues a 60-second, in-memory, one-time 256-bit confirmation token (`POST /api/v1/confirm`)
  bound to `(sessionID, action, canonicalTarget)` along with a host-verified effect summary, and
  consumes it once on `POST /api/v1/actions/execute` (`DirectConfirmationGate`). Missing, expired,
  reused, or mismatched confirmations, and any request arriving via Supabase (`executeRemote`), are
  refused with explicit codes (`direct_only`, `confirmation_missing`, `confirmation_expired`,
  `confirmation_reused`, `confirmation_mismatch`). Agents cannot obtain or use confirmations: no MCP
  tool or admin socket mints them, tokens stay strictly in host memory (never logged or written to
  disk), and Direct Web session credentials are never exposed to agents. Folder selection for adding
  projects (`GET /api/v1/fs/folders`, `ProtectedFolderPolicy`) lists child directory names only
  (never files or file contents), resolves symlinks, and refuses `~`, `/`, app data roots,
  `Switchboard-sandbox`, `ExternalSandboxPlanner.protectedPaths`, `~/.config/gh`, provider homes
  (`~/.claude`, `~/.codex`, `~/.gemini`), and system roots. Actions using this gate: `add_project`
  (1/2), `delete_project` (2/9; archives active chats, leaves disk files untouched, refuses when
  scheduled jobs exist), and `launch_plan_step_full_access` (18/10; `narrowAccessBlocked` plans,
  target bound to step title/prompt/project), and the project settings below; the autonomy and
  Watchdog actions below.
- **Long approvals, large forms and Mac-only cards on the web (2026-12-30):**
  - *Cut approval text is never approved blind:* above 32,000 characters `canAllow` stays false. The
    web loads the text in pages (`approval_detail`); only the last page has the SHA-256 of the whole
    text, and the host accepts `allow-full|allow-turn|allow-chat:<sha256>` only when it matches the
    request that waits now and the provider offered the scope.
  - *Large forms:* `interaction_detail` pages and `RemoteControl.answerInteraction` follow the same
    digest rule. The secret check reads the whole field list before any cut, so a form with a secret
    field is never sent and never answered remotely.
  - *Mac-only Overview actions (`requires: "mac"`):* refused as commands on both transports. Only
    `run_overview_card_action` behind the Direct confirmation runs them; the token fits one card
    digest, action and input. `browser_assist` cards stay on the Mac, also over Direct.
  - *Queued plans:* `handoff-plan-launch-queued:` starts a plan in the project's own role, like the
    Mac's button; a `narrowAccessBlocked` plan still needs the Direct confirmation.
- **Autonomy, Watchdog and the task hand-off on the web (2026-12-30):**
  - *More power is Direct-only with a confirmation:* `enable_autonomy` and `clear_autonomy_pause` (target
    `autonomy`; the latter resets only the circuit breaker, never budgets or quotas), `install_watchdog`
    (target `watchdog`; only the script of the running build), `raise_project_autonomy_mode`
    (`DirectProjectActionTarget` with the mode in `value`), `confirm_manual_live`
    (`DirectConfirmManualLiveTarget` with `installed_unpublished`, for changes whose publication failed, and the
    `confirmDigest` CAS over the entries and `bundleSHA256`; never over Supabase), `cancel_orphan_train`
    (`DirectProjectActionTarget` with the orphaned verification train ID in `value`), and
    `run_needs_network_standard` (`DirectProjectActionTarget` with the quarantined `needs_network` run ID
    in `value`; starts that item once under the standard `autonomy-backlog-worker` role). The host checks
    each again on execution.
  - *Less power works on both transports without one:* `set_autonomy_enabled` only with `enabled: false`,
    `set_project_autonomy_mode` only to the current mode or a lower one. The other direction is refused
    as a command, also over Direct.
  - *Assistant & project boundaries (2027-01-02), the same split:* Direct with confirmation only for `set_assistant_mode` to a higher mode
    (`DirectAssistantModeTarget`; `live` needs 15 judged shadow decisions, or `earlyLive` with passed evals),
    `set_offline_backlog_worker` with `false` in `value` (gives the network back),
    `set_project_delivery_boundary` with `own` in `value` (widens `client -> own`, allowing `fullCycle` merges/pushes to main),
    `set_assistant_project_enabled` with `true` in `value` (adds the project to `SavedState.assistantEnabledProjects`),
    and `assistant_redo_decision` of a published decision (`DirectAssistantRedoTarget`, digest CAS; a revert commit through the release pool, refused for `client` projects).
    As commands on both transports: a lower assistant mode or `off`, `set_offline_backlog_worker` with `enabled: true`,
    `set_project_delivery_boundary` with `deliveryBoundary: "client"` (narrows `own -> client` and downgrades ready branches to `branchOnly`),
    `set_assistant_project_enabled` with `enabled: false` (cancels that project's open assistant runs, withdraws its unpublished `.assistantReversible` runs, and returns ownership to legacy protectors),
    the redo of an unpublished decision, `assistant_decision_feedback`, `assistant_briefing_dismiss`, and `assistant_plan_action` with the plan's digest.
  - `set_coordinator_agent` and `start_coordinator` with `agent` choose only among agents that keep the
    coordinator's strict `Reader` role.
  - `hand_off_autonomous_tasks` starts one ordinary chat with the project's own role for a set of finished
    and stuck tasks of shared projects. It merges nothing, and the same set never gets a second active chat.
- **Web project settings: widening vs narrowing (2026-12-30):** the host, not the browser, decides
  which changes take rights away.
  - *Widening is Direct-only with a confirmation:* `widen_project_role`, `enable_project_add_on`,
    `add_project_folder`, `grant_project_folder_write`, `enable_project_access_preset`, and
    `relocate_project`. The target is canonical JSON (`DirectProjectActionTarget`: project, value,
    path, writable), so a token fits only that project, value and resolved folder; for
    `relocate_project` it is also bound to the project it would merge into. The host checks the
    change again on execution. Folders go through `ProtectedFolderPolicy`; `mode=folder|relocate` of
    `GET /api/v1/fs/folders` additionally offers folders of existing projects, nothing else.
  - *Narrowing works on both transports without a confirmation:* `RemoteControl.narrowProjectAccess`
    (`role`, `remove_add_on`, `folder_read_only`, `remove_folder`, `remove_access_preset`) removes
    only a right the project has now; everything else is refused, also over Direct.
  - *Settings proposals follow the same split (2027-01-01):* a `safe` proposal is approved with one ordinary
    `allow` command on both transports. A `boundary` one is refused as a command, also over Direct, and stays
    pending; only `apply_settings_proposal` (`DirectSettingsProposalTarget`: chat, handle, SHA-256 `digest` of the
    reviewed content) applies it after the Direct confirmation. Declining works everywhere. The snapshot's
    `appSettings` and `projectSettings` carry no secrets; shared folder and backlog hub paths go only over Direct.
  - *Dimension-strict role rule (`ProjectAccessChangePolicy.isStrictlyNarrowerRole`):* a role change
    is narrowing only between built-in roles, to a lower rank, when no profile dimension gains a
    right. Editor -> Reader (network, connectors), Developer -> Reader (connectors, no prompts) and
    Routine operator -> Developer (prompts, `.env*`) therefore need the Direct confirmation;
    Operator -> any built-in role and Developer -> Editor do not. Custom roles always need it.
  - *Host paths stay Direct-only:* `RemoteProject` carries only access set IDs and names and the
    narrower role IDs. Project and extra folder paths are only in `DirectProjectMeta`
    (`DirectRemoteEnvelope`, `DirectSnapshotDelta.projects`).
  - Both ways save through `updateProjectRoles` (grant origins, `userChrome` revocation, coding
    worker stop) and then `autonomyBacklogExecutor.reconcile()`, like the Mac's own settings.
- **Direct file previews & sandboxed HTML (2026-12-30):** a paired Web session reads files of a chat's
  folder over Direct only (`DirectFilePreviewHandler`). Absolute and `~/` paths work only when they
  resolve inside that folder. `.git`, secret `.env*` files, `closedFolders` (`~/.ssh`, `~/.aws`,
  `~/.gnupg`, app data) and links that leave the folder are refused.
  - *Pages:* `html-token` needs the cookie and the origin token. It returns a 300-second HMAC link bound
    to chat, session and the page's own folder; each request checks the pairing and the paths again.
    The link opens every allowed file of that folder, so a page at the project root covers the project.
  - *Isolation:* pages get `sandbox allow-scripts allow-forms allow-popups; connect-src 'none'`. Without
    `allow-same-origin` the origin is opaque: no app cookie, storage or API. `Referrer-Policy:
    no-referrer` keeps the link out of requests. `media-signed` still sends HTML and SVG as text.
  - *Residual:* `connect-src` does not stop images, scripts, forms or navigation to other hosts, so a
    page can send out its own content and its link. The link works only where the Direct host is
    reachable, until it expires.
- **All projects on the web (2026-12-22):** the Mac publishes active chats of every project except
  deleted ones to the owner's Supabase and accepts the owner's web commands for them
  (`SavedState.remoteProjectIDs`); no per-project opt-in. Projects hidden in the Mac sidebar are
  included in a separate web section. Archived chats stay out until restored.
- **Voice dictation with Claude sign-in (2026-12-01):** the Mac app may pass its profile's Claude
  access token in memory only to Anthropic's speech-service upgrade request (`ClaudeDictation`,
  `User-Agent: Switchboard/<version>`, no `x-app: cli`, never logged/retried/refreshed). App UI
  only, not an agent tool. Ephemeral remote dictation packets over owner-scoped Supabase Broadcast
  are accepted for shared writable chats while remote access is enabled; the Claude token stays on
  the Mac.
- **Live reply text on the same Broadcast topic (2026-12-24):** the Mac sends text and current
  action of the published chat shown on a present phone as `live` packets on private
  `dictation:<owner>` (owner-only RLS unchanged). A phone's only `live` packet names the chat on its
  screen (`watch`), accepted only for non-archived chats of published projects; it starts, changes
  and approves nothing. Commands still go only through `remote_commands`.
- **PsyWiki remote attachments (2026-12-06):** authenticated web clients may stage readable
  recordings over HTTPS in private owner-scoped Supabase Storage for up to 24 hours. The Mac host
  validates owner/device/project/chat/command binding, size, signature, and SHA-256 before
  acknowledging. Interactive project roles receive a read-only grant for their own chat inbox (never
  shared photo stores; scheduled jobs receive none) and, for projects with the transcript-job entry
  point, one writable journal directory per verified recording digest (excluding the journal parent
  and other recordings).
- **User activity:** the app reads only which app is in front and the time since the last input
  event (`CGEventSource`); it never reads keys, clicks or page content, and needs no macOS
  permission.
- **Retired surfaces (Wave 5A & 5C, 2026-12-20):**
  - Native iOS app (`Mobile/`), `APNs.swift`, `RemoteFileReader.swift`, `remote_files` methods, iOS
    scripts, and channel 3 `install_mobile_app` retired (D2). `Switchboard.APNs` stays in
    `KeychainItemRule.reserved` until post-soak revocation (`5A-SQL`). Switchboard Web, `original:`
    attachments (`remote_attachments`), and Web Push (VAPID) remain active.
  - Chrome IndexedDB transfer (`browser_import_indexeddb`, `ChromeIndexedDB*`) removed (D6).
    `browser_import_session` (cookies + Local Storage), `switchboard_user_chrome`, and
    `switchboard_mail` remain unaffected.

## Known gaps

Check this list before treating a failure as a new defect.

- **Codex plan reviewer has no file tools:** with the shell off, Codex 0.160.0 offers no read-only file or
  search item, so a Codex `/cross-review` gets only `list_backlog`; Claude and Antigravity also read files.
- **Claude OAuth expiry under `nono`:** the CLI cannot refresh its fd-3 token inside `nono`.
  Before launching a chat, coding worker, or generation runner under `nono`, the host proactively
  refreshes an expiring `ClaudeHome` OAuth token via `ClaudeOAuthRefresher`; only if host-side
  refresh fails does an interactive launch fall back to the CLI Seatbelt sandbox so the CLI can
  renew the Keychain item itself (CoreSimulator and other Mach services stay closed there, and a
  boundary turn longer than remaining token lifetime still ends with an authentication error).
- **Claude CLI built-in plugins:** CLI plugins (e.g. `cc-plugin-privacy`) can refuse calls before
  Switchboard is asked (`Permission to use <tool> denied by plugin <name>`). None of the four
  channels controls them (Operator included); the adapter displays a RU/EN warning notice.
- **Pipes between two mediated commands hang (`nono 0.81.0`–`0.83.0` defect):** `recv_fd_via_socket`
  on macOS lacks `FD_CLOEXEC`, so concurrent mediated children inherit each other's pipe FDs and hang
  waiting for EOF (`git diff | git apply`, `git show | git hash-object --stdin`, `git ls-files | git
  add --pathspec-from-file=-`, `gh`/`security` pipes). Mitigation refuses `git hash-object [--stdin |
  -w --stdin | --stdin-paths | -w --stdin-paths]` and `git ... --pathspec-from-file=-` (`--pathspec-from-file -`)
  with file-route text. `git am` and `git apply` that read the patch from a pipe are refused (exit 126, user
  decision 2026-12-30) by a `git` function in the agent `.zshenv` (`AgentZshEnvironment.gitPipeGuard`), because nono's
  argv rules cannot express "no patch file" behind `-C <path>`; it also refuses a plain writer, and `command git`, other
  shells and subprocesses pass it by. Other stdin-reading mediated pipelines still hang if fed by another mediated
  command. Plain-writer to mediated-reader and mediated-writer to plain-reader work.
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
- **Hugging Face tokens on fallback paths:** the token files are closed only under `nono`, not on
  Claude's CLI-sandbox and Codex's native fallbacks. A token in another place (`HF_HOME`, `HF_TOKEN`)
  is not covered.
- **Ask list on Claude's CLI-sandbox fallback:** a sandboxed ask-list command is asked by the hook,
  but `permission()` can still answer it as `sandboxed`; the matrix above describes the policy, not
  this path.
- **Shell keywords hide a command from the role lists:** `do rm -rf /`, `then sudo ...` inside a
  loop or a condition do not match the deny list, the ask list or the root removal rule, because the
  parser keeps the keyword as the command name. The boundary still limits what such a command
  reaches.
- **Coordinator cleanup class (Y1) narrow scope:** its grammar takes literal absolute paths only (unquoted, or
  single/double-quoted for paths with spaces such as `Application Support`). Relative paths and `$TMPDIR` stay
  red because the shell's current folder or variable state is not proven from the command text; nested `.git`
  entries (including SwiftPM checkouts inside `.build`) also stay red.
- **`narrowAccessBlocked` sees only app refusals:** the stop of a plan that runs as `autonomy-no-secrets` reads the
  capability ledger. A refusal by the OS sandbox (`Operation not permitted` in a shell command) and commands of
  Codex under the boundary leave no row there, so the plan goes on; the closed access stays closed.
- **Settings proposals from the coordinator:** an applied proposal (folder, Keychain item) changes
  the project for its other chats; the coordinator itself does not receive it.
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
- **Antigravity `research` subagent has no shell under `nono` (verified on 1.6.2):** the built-in
  subagent hardcodes `RunCommandToolConfig.read_only_sandbox` (`exebox`: `$HOME/.gemini` and
  `/usr/bin/sandbox-exec`), ignores `--gemini-dir` and `ANTIGRAVITY_GEMINI_DIR`, and has no CLI flag or
  `settings.json` switch. macOS rejects the nested Seatbelt sandbox, so its `run_command` fails.
  The boundary stays as it is (invariants 7-8: no `~/.gemini` grant, no run without `nono`).
  `AntigravityToolGuidance.antigravityResearchSubagent` tells the agent to use
  `invoke_subagent(TypeName="self")` with read-only instructions; that subagent has the chat's own
  access, so read-only is an instruction there, not a limit.
- **Open live verification items:**
  - `switchboard_user_chrome` extension rev 5 / runtime rev 8 (`batch`, `controlsOnly`, `upload`
    with `fileChooserOpened`) live check after reloading extension in `chrome://extensions`.
  - Scheduled Antigravity run in UI, ACP scope replacement / fallback notice / mediated `git push`
    & `gh`, and `switchboard_user_chrome` in Antigravity.
  - Codex live check for an ineligible project's unrunnable-command fallback notice.

## Code map

| Area | Files |
| --- | --- |
| Profile and support declarations | `Sources/AgentContract/AgentPermissions.swift` |
| Roles, add-ons, resolution per chat | `Sources/AppCore/AgentRoles.swift`, `Sources/AppUI/WorkspaceModelPermissions.swift` |
| Access sets, command sandbox compile | `Sources/AppCore/AccessPresets.swift` |
| Named Keychain items: validation, reserved list, argument forms, card lines | `Sources/AppCore/KeychainItems.swift` |
| Nightly local and encrypted Google Drive or S3/R2 SQLite backups (host-only Keychain and `<dataRoot>/rclone.conf`) | `Sources/AppCore/SQLiteBackupManager.swift`, `Sources/AppCore/RcloneGoogleDriveTransport.swift`, `Sources/AppUI/WorkspaceModel+Backups.swift` |
| Trusted-command matcher & Bash matrix | `Sources/AppCore/AgentCommandPolicy.swift` |
| Approval metadata & coordinator classifier | `Sources/AgentContract/AgentRuntimeEvents.swift`, `Sources/AppCore/CoordinatorApprovalClassifier.swift` |
| External boundary: helper check, planner, policy, launch, teardown | `Sources/AppCore/ExternalSandbox.swift`, `NonoRuntime/`, `scripts/prepare-nono.py` |
| Relay for app-owned MCP servers | `SandboxRuntime/`, `Sources/AppCore/SwitchboardMCPServers.swift` |
| Codex wiring | `Sources/CodexAdapter/CodexIntegration.swift`, `Sources/CodexAdapter/CodexClient.swift`, `Sources/CodexAdapter/CodexConnection.swift`, `Sources/CodexAdapter/CodexConfiguration.swift` |
| Claude wiring | `Sources/ClaudeAdapter/ClaudePermissions.swift`, `Sources/ClaudeAdapter/ClaudeIntegration.swift`, `Sources/ClaudeAdapter/ClaudeBoundary.swift`, `Sources/ClaudeAdapter/ClaudeOAuthRefresh.swift` |
| Antigravity (ACP) wiring | `Sources/ACPAdapter/ACPIntegration.swift`, `Sources/ACPAdapter/AntigravityProfile.swift`, `Sources/ACPAdapter/ACPGeneration.swift` |
| App-owned tools | `ChatDirectoryRuntime/`, `Sources/AppUI/AutonomySelfCheckRig.swift`, `Sources/AppUI/AppRestart.swift`, `Sources/AppCore/AntigravityToolGuidance.swift`, `BrowserRuntime/`, `Sources/AppCore/BrowserAssist.swift`, `Sources/AppUI/BrowserAssistCenter.swift`, `UserChromeRuntime/`, `MailRuntime/` |
| Direct-only Web confirmation gate & folder policy | `Sources/AppCore/DirectConfirmationGate.swift`, `Sources/SwitchboardShared/DirectRemoteProtocol.swift`, `Sources/DirectRemote/DirectRemoteServer.swift`, `Sources/AppUI/DirectRemoteHost.swift`, `Sources/AppUI/WorkspaceModel+RemoteCommands.swift`, `Web/src/components/DirectActionsContext.tsx` |
| Coordinator-Assistant & delivery boundary | `Sources/AppCore/AssistantPolicy.swift`, `Sources/AppCore/AssistantActionGate.swift`, `Sources/AppCore/HostGitReadOnlyHandler.swift`, `Sources/AppCore/AssistantBriefing.swift`, `Sources/AppCore/AssistantVideoGuideRunner.swift`, `Sources/AppUI/AssistantInvestigator.swift`, `Sources/AppUI/AssistantEngine.swift`, `Sources/AppUI/WorkspaceModel+AssistantBriefing.swift` |
| Project card actions | `Sources/AppCore/OverviewAction.swift`, `Sources/AppCore/OverviewActionScript.swift`, `Sources/AppUI/OverviewActionCenter.swift`, `Sources/AppUI/WorkspaceModel+RemoteCommands.swift` |
| Overview coordinator | `Sources/AppUI/OverviewCoordinator.swift`, `Sources/AppCore/AccountLimitsSnapshot.swift`, `Sources/AppUI/AccountLimitsSnapshotHandling.swift`, `ChatDirectoryRuntime/limits.py`, `Sources/AppUI/WorkspaceModel+BackgroundChats.swift`, `Sources/AppUI/ChatArchiveHandling.swift`, `Sources/AppCore/ChatArchiveRequests.swift`, `ChatDirectoryRuntime/archive.py`, `Sources/AppUI/CoordinatorChatControlHandling.swift`, `Sources/AppUI/CoordinatorPlanControlHandling.swift`, `Sources/AppUI/AutonomyPlanQueueReconciler.swift`, `Sources/AppUI/AutonomyBacklogExecutor.swift`, `Sources/AppUI/AutonomyDeploymentCoordinator.swift`, `Sources/AppUI/HandoffProposalHandling.swift`, `Sources/AppUI/HandoffPlanHandling.swift`, `Sources/AppCore/AutonomyLaunchGate.swift`, `Sources/AppCore/HandoffPlanAutoAdvance.swift`, `Sources/AppCore/CoordinatorChatControlRequests.swift`, `Sources/AppCore/CoordinatorActionLog.swift`, `Sources/AppCore/CoordinatorAccessTriage.swift`, `Sources/AppUI/CoordinatorAccessHandling.swift`, `ChatDirectoryRuntime/chat_control.py`, `Sources/AgentContract/AgentValues.swift` |
| Settings proposals | `Sources/AppCore/SettingsProposals.swift`, `Sources/AppCore/SettingsProposalBoundary.swift`, `Sources/AppUI/SettingsProposalView.swift`, `Sources/AppUI/WorkspaceModel+SettingsProposals.swift` |
| Settings UI | `Sources/AppUI/ProjectSettingsView.swift`, `Sources/AppUI/ProjectPermissionsView.swift`, `Sources/AppUI/SharedRootsSettings.swift` |
| Ledger and review | `Sources/AppCore/CapabilityLedger.swift`, `Sources/AgentContract/AgentRuntimeEvents.swift`, `.agents/skills/access-review/` |
| Agent-facing instructions and refusal texts | `Sources/AppCore/AgentAutonomy.swift`, `Sources/AppCore/BrowserGuidance.swift`, `Sources/ClaudeAdapter/ClaudeIntegration.swift`, `Sources/ClaudeAdapter/ClaudeBoundary.swift` |
| Build under the boundary | `scripts/swift-task.py` |
| Skills in chats (user and project) | `Sources/AppCore/ProjectSkills.swift`, `Sources/ClaudeAdapter/ClaudeSkills.swift`, `Sources/CodexAdapter/CodexClient.swift` |
