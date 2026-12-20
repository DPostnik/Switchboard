# Permission Model — Historical Rollout Diaries (2026-11 – 2026-12)

Archived from `PERMISSIONS.md` in Wave 7C (2026-12-20). This file preserves historical implementation diaries, rollout notes, retired-surface records, and dated live-verification logs moved out of `PERMISSIONS.md` (§5 commit logs and post-§9 rollout notes).

For the active permission model, invariants (1–16), taken decisions, current state, and open known gaps, see [`PERMISSIONS.md`](../../PERMISSIONS.md).

---

## 1. Early Boundary & Codex/Claude Rollout Diaries (2026-11-12 – 2026-11-15)

### Claude phases B2+B3 and Steps 2–4 (2026-11-12)

Claude phases B2+B3 were published as `524ba0e` (with the relay fix: app-owned servers start in the project folder, for both providers) and verified live in super-wiki on 2026-11-12: environment marker, project writes without a prompt, a read outside refused with reason `outsideBoundary` and the route text, resume after an app restart, browser tools through the relay. `scripts/probe-claude-nono.py` check 6 (sub-agent teardown) originally reported `fail` because the CLI starts each background Bash task in its own process group; this was later fixed by `ProcessGroupTerminator` (2026-12-10) and `probe-claude-nono.py` was retired in Wave 7B-3 (2026-12-20).

Steps 2–4 of the permission-model handoff were published on 2026-11-12 (`3ace4fc`, `522d4a3`, `742d4ba`, `0f931ec`, then `429754a`, `a4a2e25`). Checked live in this project from a Claude chat under the boundary: the request card with continuation and process replacement (three applied requests, both directions), `app_log`, `request_app_restart` with its continuation, mediated git (`status`, `fetch`, `push`), and a whole queue cycle (submit, build, codesign, tests, install, `confirm-live`, publish). A Codex Developer chat under the boundary (chat `4DA55008`, build 495): marker `1`, mediated `pgrep` and git with no prompt, `ls ~/Documents` refused by the OS, one proposal written through `$CODEX_THREAD_ID`, the card shown, Reject delivered the fixed message and the agent stopped with no workaround (0 denied-then-retried).

On 2026-11-12 the user applied the settings proposal removing `/usr/bin/log show` and `zsh scripts/request-app-restart.sh` from this project's trusted commands, moving this project's Claude chats under the external boundary.

### Codex 0.167.0 resumed-context delivery (2026-11-15)

The existing `developerInstructions` override does not update an established resumed model context. The adapter also sends the same fixed app-owned guidance through `turn/start` `additionalContext` application fragments (developer authority), gated to this exact checked protocol. UTF-8 chunks preserve the provider's 1,000-token per-value cap. No user input, permission, grant or retry policy changes. Cold resume may repeat the current update once; compaction rebuilds the current configured developer bundle. Runtime instruction mutation without worker replacement is outside this contract.

### Codex chat inspection rollout (2026-11-12)

Channel 3 used the same `ChatDirectoryRuntime` reference allowlist as Claude. Directory arguments are part of the dedicated worker scope; adding or revoking the server replaces only that worker before submission. First-turn scope follow-up reserved the chat ID and its diagnostics/reference-only server arguments before creating a provider session so Codex would not release an unsaved empty thread. Disabling the duplicate diagnostics server retained a valid stdio transport (`/usr/bin/false`, empty arguments, disabled and not required) because Codex validates even disabled entries. (Superseded by always-on cross-chat reading on 2026-12-11 and unified `SwitchboardMCPServers` in Wave 6A-1 on 2026-12-20.)

### Codex login-shell PATH fix (2026-11-13)

Found live in Codex chat `D12755A8` (`arena-hw-bench`, build 508): Codex 0.167.0 runs shell commands as `zsh -lc`, reading `/etc/zprofile` (`path_helper -s`), which put `/usr/bin/git` ahead of nono's shim folder so mediated `git`, `gh`, `pgrep`, `security` ran unmediated without Keychain. Fixed via `-c allow_login_shell=false` (`CodexConnection.boundaryArguments`, `boundaryEnvironment`) with Claude's base PATH (`/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`) plus inherited absolute entries. Checked live 2026-11-13 (chat `D12755A8`, build 513): `which -a git` printed `shims/git` first, `git ls-remote --heads origin` on private https returned 2 heads, and mediated `pgrep -lf Switchboard` saw processes outside the sandbox.

### Narrowed mediated `git` and `gh` rollout (2026-11-13)

- Mediated `git` switched to `resolveGit` (Homebrew git, else `xcrun --find git`) on 2026-11-12 because `/usr/bin/git` is Apple's `xcrun` shim and failed inside a mediated sandbox.
- Narrowed `git` and `gh` checked live 2026-11-13 (Claude chat `4942F27A`, build 508): local git kept global identity, `GIT_EDITOR=true` and `:` worked, aliases got no Keychain, `GIT_CONFIG_COUNT` injection was ignored; `fetch`, `-C <project> ls-remote --refs`, and `push --dry-run` worked; `pull` and `credential` were refused with the route text; `-c ... push` routed to the local sandbox (`transport 'https' not allowed`); the queue published the change itself under narrowed git.
- `gh` under the boundary (fixed 2026-11-13, seen live in Codex chats `2849861C` and `92CF9E1E`): removed `~/.config/gh` from the `github` access set's session reads; granted `~/.config/gh` read-only solely to `gh`'s sandbox when `hosts.yml` has no plain-text `oauth_token`; chained `gh -> git` (`from.gh`) in narrowed mode; allowed `gh`'s sandbox to exec `/usr/bin/security` via `executableFiles` (`unsafe_macos_seatbelt_rules`) after verifying `allow_direct_exec_bypass` only affects outer exec gates.

### Process-fixture test flake diagnosis (2026-11-13)

`ClaudeInteractiveTests` flaked under the external boundary (queue logs `1297d1b3`, `f948a195`, `c24b35de`). Two root causes were fixed in tests:
1. Read races in `claudeDeveloperWritesIntoASharedFolderWithoutAsking` (fixed via atomic temp+`os.replace`, single `O_APPEND` writes, and launch logging before first frame; verified with `SWITCHBOARD_FIXTURE_DELAY_MS=150,250`).
2. `SettingsProposalLayoutTests` mutated process-wide `L10n.use` while rendering, changing the localized Claude launch identity mid-run (fixed by passing `language` to `SettingsProposalBoundarySummary` and adding `noTestSwitchesTheProcessLanguage`).

### Per-chat proposal folders, `addCommands` review, and unusable-proposal continuation (2026-11-12 – 2026-11-13)

- Per-chat proposal folders replaced agent-supplied `chat` fields (defect: Codex chat `65037D41` wrote no `chat`, so Apply continued nothing).
- Unusable or no-op proposal files in a chat's own folder queue `SettingsProposalOutcome.unusable` (at most once per chat in 10 minutes) instead of vanishing silently.
- `addCommands` review (`SettingsProposalBoundary`) warns when an added trusted command has no effect under the boundary or forces fallback (defect: psy-wiki Claude chat `9D550E53` applied `scripts/transcribe-audio` which still could not read Keychain).
- Named Keychain item read checked live 2026-11-13 (psy-wiki, Claude chat `1D20A230`, build 502): script failed, agent wrote `addKeychainItems`, user applied on card, chat continued and completed Deepgram transcription; signing still found Apple Development identity.
- Project skills (`ProjectSkills`) checked live 2026-11-13: Claude listed `project:<name>`, Codex listed bare names with no duplicates.

### Missing explicit folders (2026-11-15)

Channel 1 compilation fix: saved explicit folders that do not exist remain omitted from nono (never replaced by parent, never created by planner). Both providers diagnose exact omitted roots in chat on launch (UI events, not model context). Proposal review warns before Apply; continuation distinguishes saved vs effective access. Codex recomputes the plan at each prepare/submit with `plan.authority` in dedicated-worker scope, replacing the worker tree on the next message if filesystem changes alter compiled grants.

### Docker daemon socket (2026-11-20)

Found in `sportradar-engineering-exercise`: granting `~/.docker` failed with EPERM on `/var/run/docker.sock` (`~/.docker/run/docker.sock`) because nono 0.81.0's `deny_credentials` blocks `~/.docker`. Implemented via opt-in `docker` access set (`AccessPreset.unixSockets`) passing `--allow-unix-socket` + `--bypass-protection` on the single resolved socket file and pointing `DOCKER_CONFIG` to an empty temp dir in the worker's temp grant. `protectedHomePaths` mirrors nono's `deny_credentials` and `deny_keychains_macos`.

### Mediated pipe hang mitigation & env-file verification (2026-11-21)

Found live when a Claude chat's `git show HEAD:PERMISSIONS.md | awk ... | git hash-object -w --stdin` hung >30 min due to nono's `recv_fd_via_socket` missing `FD_CLOEXEC` on macOS. Checked live 2026-11-21 (isostudio, Claude chat `32CBECA8`, build 565): `printf x | git hash-object --stdin` refused immediately with exit 126 and file-route text; `/usr/bin/security list-keychains` refused by hook (`denyList`); listed item read `security find-generic-password -s isostudio-sentry -a auth-token -w | wc -c` ran; Read opened `.env.example` and refused `.env`.

On 2026-12-10, session `.env` denies switched from `filesystem.deny` globs (~1.4–2.2 s `walk_and_match` on 180k-entry checkouts) to anchored Seatbelt regex denies in `unsafe_macos_seatbelt_rules` (~0.03 s in `nono run --dry-run`).

---

## 2. Retired Surfaces (Removed in Wave 5A, 2026-12-20)

### Native iOS signing workflow, `install_mobile_app`, and APNs signing key (2026-11-13 – 2026-11-14)

- `scripts/install-mobile-manual.py` built unsigned in channel 1 with macro sandbox disabled, then called mediated `codesign` in channel 2.
- Channel 3 `install_mobile_app` (user decisions 2026-11-13 and 2026-11-14) staged signed `.build/*/Build/Products/{Debug,Release}-iphoneos/*.app` bundles into Switchboard-sandbox, verified team `4M74WJDNSW`, enforced per-app-ID ownership (`bundle-<sha256>.json`), and recorded durable attempt receipts before CoreDevice dispatch. Verified live in Developer on 2026-11-13.
- Native APNs push signing key (`Switchboard.APNs.v1`, account `auth-key`) was read/written directly by the Mac app via Security.framework without exposing PEM/JWT to agents.
- **Retirement (Wave 5A, 2026-12-20, user decision D2):** `Mobile/`, `APNs.swift`, `RemoteFileReader.swift`, iOS build/install scripts, and `install_mobile_app` were removed. `Switchboard.APNs` remains in `KeychainItemRule.reserved` until post-soak revocation (`5A-SQL`). Web Push (VAPID) and Switchboard Web remain active.

### Mobile settings decisions rollout (2026-11-12 – 2026-12-10)

Channel 4 proposals were published as pending chat approval cards through the authenticated remote database using a host-owned single-use UUID handle and an explicit `project-settings` decision marker. On 2026-12-10, Switchboard Web (`Web/src/components/Dock.tsx`, `Web/src/protocol/commands.ts`) reached parity with iOS (and remains the active remote client after Wave 5A retired `Mobile/`).

---

## 3. Feature Rollout Notes (Archived from Post-§9, 2026-11-14 – 2026-12-19)

### User Chrome extension & coordinator rollout (2026-11-14 – 2026-12-19)

- **Profile rename & code-first discovery (2026-11-14):** extension Save sends `profileRenamed` metadata over the native connection; `resolve-pairing-code` is authenticated with the app's control token and fails closed on missing/duplicate codes without auto-pairing or moving chat grants.
- **Extension tools & sensitive-field rules (2026-11-14):** added typed coordinate clicks (`x,y` invalidated on scroll/resize/navigation), closed key list with modifier chords, `set_value`, `waitSeconds <= 10`, and screenshot `clip`; sensitive-field rules cover coordinate clicks, focused elements, and file inputs; out-of-process frames stay refused.
- **Tab ownership & visual indicators (2026-11-18):** per-chat tab leases enforced by coordinator and extension; passive outline, badge, and temporary pointer drawn in an isolated world while leased.
- **File uploads (2026-12-17, ext rev 4 / runtime rev 6):** `switchboard_user_chrome_upload` supports `<label>`/wrapper/button `ref` or `x,y` via `Page.setInterceptFileChooserDialog` + `DataTransfer` in isolated world and `upload-chunk` staging up to 15 MiB; coordinator validates project-local regular files with `O_NOFOLLOW` and sends bytes only; `window.showOpenFilePicker()` without `backendNodeId` fails closed.
- **Per-chat `actionId`, lease-fence, compact observations, and batch (2026-12-18, ext rev 5 / runtime rev 7–8):** `scoped_action_id` (`act_<32hex>`) with transactional `PRAGMA user_version 0 -> 1` migration (`.pre-v1.bak`); `observationRequired` fence after `unknown` mutation outcomes; `--max-observation-bytes` (`9000` for Antigravity, `24000` default); `controlsOnly` up to 800 controls, inline `readComboboxOptions`, and typed ref-only `input(action="batch", steps=[...])` (1–15 steps, fail-fast without replay). Live verification of rev 7 passed (`8126EB17`).
- **Wave 3A-2 (2026-12-19):** consolidated Claude, Codex, and Antigravity User Chrome instructions into one localized RU/EN builder `BrowserGuidance.userChrome(style:language:)`.

### Attachment read parity (2026-11-14)

Channel 1 compiles read-only grants for `dropped-files` and `mobile-photos` (never the app data root or provider credentials) in the shared external-boundary planner for both providers, matching Claude's native Read/sandbox policy. Stores are created before planning so existing workers can read later attachments.

### Claude connector scopes (2026-11-15)

The external-boundary launcher preserves the profile OAuth document's actual scopes in `CLAUDE_CODE_OAUTH_SCOPES` (replaced, never unioned; absent metadata adds no connector scope) because Claude Code 2.1.325 defaulted fd-3 credentials to inference/upload scopes and returned early from the connector loader without `user:mcp_servers`. Token still travels only through fd 3.

### Antigravity (ACP) rollout & live verification log (2026-12-08 – 2026-12-19)

- Verified live (2026-12-08 build 623/625; 2026-12-10 build 641): isolated sign-in (`--gemini-dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true`) and `usage --json`, `SWITCHBOARD_EXTERNAL_SANDBOX=1`, `nono` `shims/git` first in `PATH`, zero prompts for ordinary commands (`boundary`), OS `Operation not permitted` on `ls ~/Documents`, `sudo` refused without prompting (`denyList`), live `switchboard_browser` (`browser_open`/`browser_close`) over `mcp_relay.py` in Developer chat `2e09c573`, live `askList` prompt (`rm -rf` on nonexistent path), live `ask_question` → `elicitation/create`, live `invoke_subagent`, and live `switchboard_chats` (`request_app_restart` round-trip with automatic continuation, `app_log`, `project_diagnostics`).
- Verified on `Antigravity ACP Server 1.5.26` (2026-12-12): `session/new` merges `_meta.antigravity.systemPrompt.append` into `sessionCustomAgent`, whereas `session/resume`/`session/load` only sets `TurnOverlay` (verified in session `e93b1085`). Pre-existing resumed sessions and boundary-mode transitions therefore receive one `<switchboard-instructions>` block on the next turn's `session/prompt`, tracked by `ACPSessionRecord.systemPromptDigest`.
- Wave 2B-1 (2026-12-19): removed `GeminiProfile`, `AgentIntegrationFactory.geminiProfile`, and `scripts/audit-gemini-tools.py`; kept read-only viewing of historical Gemini chats and `JobEngine.gemini` decode compatibility.
- Wave 2B-2 (2026-12-19): removed remote ACP registry (`AgentCatalog*`, `npx` installer), keeping `BinaryArchiveInstaller` + `AgentCatalogProcess` for `AntigravityProfile.pinnedArchive`.
- Wave 2C (2026-12-19): removed legacy print-mode `ClaudeJobRunner`; all scheduled Claude jobs run through `ChatScheduledExecutor` + `ClaudeIntegration`.
- Wave 2D (2026-12-19): removed `PortableWork`, `HandoffSummary`, `ScheduledJobs.swift`, `ScheduleImport.swift`, and `ScheduleControl.importRequest`; kept SQLite decode compatibility for downgrade safety.
