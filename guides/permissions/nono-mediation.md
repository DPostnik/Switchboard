# External boundary (`nono`), access sets & mediation

Companion guide to [`PERMISSIONS.md`](../../PERMISSIONS.md) (§1, §3, §4, §5). State described: 2026-12-31.

## Access sets (`AccessPresetCatalog.all`)

Access-set paths open inside the command sandbox (channel 1 session union), never for file tools (invariant 6).

| ID | Scope | Notes |
| --- | --- | --- |
| `github` | `~/.gitconfig`, `~/.config/git`; mediated `git`/`gh` | Does not open `~/.config/gh` to the session (invariant 12) |
| `node` | `nvm`, `volta`, `.npmrc` (read-only), npm/yarn/pnpm/bun caches | `.npmrc` stays read-only |
| `browsers` | Playwright/Puppeteer/Electron caches + Chromium Mach rendezvous | Appends `MachPortRendezvousServer` `mach-register` rule under `nono` |
| `vercel` | `~/Library/Application Support/com.vercel.cli` | Opens `auth.json` with Vercel token; RU/EN warning in preset description (2026-12-25) |
| `swift` | SwiftPM caches, DerivedData; `swift build/test/run/package`, `xcodebuild` | Inside `nono`, SwiftPM uses `--disable-sandbox` (invariant 8) |
| `python` | `uv`, `pyenv`, pip/uv/Hugging Face caches | HF token files remain denied by `protectedHomePaths` / `deniedSecretFiles` (2026-12-25) |
| `homebrew` | `/opt/homebrew`, Homebrew caches/logs | Software-wide changes; opt-in |
| `agent-clis` | `~/.local/bin`, Claude/Codex skills and shared rules (read-only) | Excludes agent transcripts |
| `downloads` | `~/Downloads` (read-only) | Opt-in |
| `apple-signing` | Provisioning Profiles + mediated `codesign` and `security find-identity` | Uses Keychain certificates through channel 2 |
| `docker` | Resolved Docker daemon socket only (`/var/run/docker.sock`, `~/.docker/run/docker.sock`) | Opt-in (no markers); `--allow-unix-socket` + `--bypass-protection` on socket file only; `~/.docker` and `config.json` stay closed; `DOCKER_CONFIG` isolated to empty worker temp dir |

## Mediated commands (`ExternalSandboxPlanner.mediatedCommandNames`)

Channel 2 commands run by the `nono` broker with their own grants. Shells and interpreters are never mediated.

| Command | Trigger | Policy |
| --- | --- | --- |
| `codesign` | `apple-signing` access set | Mediated signing with Keychain certificates |
| `security` | `apple-signing` (`find-identity`) or non-empty `Project.keychainItems` | Argument allow-list (`invocation_policy`, default deny): exact `find-identity` or `find-generic-password -s S [-a A] -w` forms; never whole Keychain or `KeychainItemRule.reserved` |
| `git` | `github` access set (or mediated git policy) | Resolved via `resolveGit` (Homebrew git, else `xcrun --find git`). Local sandbox: no Keychain/network (`GIT_ALLOW_PROTOCOL=file`, `GIT_PAGER=cat`, `PAGER=cat`, `GIT_EDITOR=true\|false\|:`). Keychain + HTTPS only for `push`, `fetch`, `ls-remote` (bare or `-C <granted-root>`), pinned to `credential.https://github.com.helper=<Apple-signed git-credential-osxkeychain>` (2026-12-28: Command Line Tools, else Xcode, else `osxkeychain` by name; Homebrew's ad-hoc helper has a `cdhash:` Keychain partition, so macOS prompts and "Always Allow" cannot be saved in the read-only sandbox), stripping caller `GIT_*` and disabling hooks/fsmonitor/askPass. `pull`, `credential`, `hash-object [--stdin \| -w --stdin \| --stdin-paths \| -w --stdin-paths]`, and `--pathspec-from-file=-` (`--pathspec-from-file -`) refused with route text. `clone` gets HTTPS without Keychain. Global `~/.gitconfig` stays effective for commit identity. |
| `gh` | `github` access set | Argument allow-list (default deny), strips `GH_*`/`GIT_*`, reads `~/.config/gh` read-only only when `hosts.yml` has no plain-text `oauth_token`, chains `gh -> git` (`from.gh`), may exec `/usr/bin/security` in its own sandbox for go-keyring. `gh auth token`, `gh extension`, `gh alias`, and leading `-R` before subcommand stay refused. |
| `pgrep` | External boundary | Mediated read-only process lookup inside `nono` |
| `ssh` | Chat-only `RoleAddOn.ssh` (Mac/Web) + `Project.sshTargets` + shell & network on | Per-target `intercept` routes for `/usr/bin/ssh` (no `allow_direct_exec_bypass`), `invocation_policy` default deny (`prefix [user@host]` only; leading flags and bare `user@host` refused), pinned `-o` options + `-i <key>` + `--` in `argv_prepend`, single-key `fs_read_file` and per-target worker `known_hosts` |

## Emergency rollback switches

Retained until 7-day Wave 7 soak completes (Wave 4A-4):

- `defaults write local.daniil.switchboard ClaudeExternalBoundaryOff -bool YES` (+ restart)
- `defaults write local.daniil.switchboard AntigravityExternalBoundaryOff -bool YES` (+ restart)
- `defaults write local.daniil.switchboard ExternalBoundaryGitNarrowingOff -bool YES` (next planned process)

## Active boundary & policy details

- **External boundary (`nono`):** pinned, bundled, vendor signature verified before each use. No
  custom broker, no Docker, no runtime download of the helper.
- **Boundary eligibility:** a project whose trusted commands `nono` cannot mediate is ineligible for
  the boundary until those commands are removed, mediated, or replaced by an app-owned tool.
- **Routine operator & `denyRootRemoval` (2026-12-25):** when `nono` is active (Claude, Codex,
  Antigravity; `enforcesAuditRoles`), `Routine operator` runs as written (`running`), never
  unrestricted, with its own roots, command sandbox and deny list; unattended actions outside the
  boundary or on the ask list are refused. Interactive `Routine operator` chats apply their role
  add-ons (`My Chrome`, `Mail and connectors`); scheduled runs never receive add-ons. When the
  boundary is unavailable or rolled back, Claude and Codex fall back to audit mode (`wouldDeny`).
  Its deny list is `sudo ` plus the structural rule `denyRootRemoval` (2026-12-25), which replaced
  the text prefix `rm -rf /` (which also refused `rm -rf /tmp/x`). `denyRootRemoval` refuses a
  recursive `rm` of `/`, the home folder, `/Users`, `/System`, `/Library`, `/Applications`,
  `/private`, `/etc`, or everything directly inside one (`/*`), in any spelling the parser sees.
  Custom roles keep the prefixes the user wrote and do not get `denyRootRemoval`.
- **Developer ask/deny lists & `roleAsk` under boundary (2026-12-25):** Developer asks for `rm -r`,
  `git reset --hard`, `git clean` and denies `sudo`, `launchctl`, `defaults write`, `diskutil`,
  `security`, `git push --force`, `osascript` (`osascript` under boundary only as a mediated command
  enabled in the role, off by default; `pkill` and `screencapture` are neither trusted nor
  mediated). Under `nono`, a Claude command on the role's ask list opens one confirmation card per
  command (`roleAsk`), without `Allow for this turn`; an earlier turn grant never covers it. An
  unattended run refuses it without a settings hint because no project setting changes a role's list.
- **`rm -r` in the temporary folder (2026-12-25, extended 2026-12-31):** under `nono`, Claude may run
  `rm -r` on `"$TMPDIR/<path>"`, `"$TMPDIR"/<path>` (also with a safe last-component filename glob such as
  `"*.log"`, never `*`, `.*` or `..`), or a command's own temporary variable (`T=$(mktemp -d)`, `W=/tmp/x`;
  full rules in [`providers-and-gaps.md`](providers-and-gaps.md)) without a prompt. The command only reads
  `TMPDIR` and runs no `eval`, `source` or `sh -c`; the real parent folder lies inside the worker's
  real temporary folder. Accepted residual risk (TOCTOU): another process of the same chat can swap
  a folder for a symlink after the check, but `rm` still reaches only what the boundary lets the
  chat write. ACP passes no temporary folder, so Antigravity keeps asking for `$TMPDIR`.
- **Named Keychain items (2026-11-12):** a project may be granted single generic-password items
  (service, optional account) via `addKeychainItems`. Enforced by `nono`'s argument allow-list on
  mediated `/usr/bin/security` (exact `find-generic-password` forms, default deny). The whole
  Keychain is never granted; Reader and Editor never get it; reserved prefixes
  (`KeychainItemRule.reserved`) stay closed: provider sign-ins, browser cookie keys and the app's own
  items `Switchboard.APNs`, `Switchboard.Mail`, `ContextDesk.MobileRemote.v1` (the remote session,
  pre-rename name), `Switchboard.WebPush.v1`, `Switchboard.BrowserImportPolicy.v1`,
  `Switchboard.SQLiteBackup` (AES-256-GCM encryption key and S3/R2 access keys for nightly SQLite
  backups; read and written only by the Switchboard host app, never passed through agents or
  Supabase `remote_commands`), `Switchboard.DirectRemote.v1` (Direct Tailscale: Web session hashes
  and bridge keys on the Mac Studio) and `Switchboard.Bridge.v1` (the bridge key on the MacBook).
  Under `nono`, bare unquoted `security find-identity` and listed item reads pass the role hook so
  `nono` enforces the exact policy.
- **Google Drive backups through `rclone` (2026-12-31):** only the Switchboard host process starts
  Homebrew's `rclone`, outside `nono`; it is not a mediated command and agents get no grant.
  - The Google sign-in lives in the app-owned `<dataRoot>/rclone.conf`. Before each run the host creates it or
    sets it to `0600`, and refuses a link. The app data folder is refused as a root for agents (`PERMISSIONS.md`, invariant 3).
  - Every run gets `--config <dataRoot>/rclone.conf` and a new environment with the same `RCLONE_CONFIG`; other
    `RCLONE_*` variables are not inherited. The user's `~/.config/rclone/rclone.conf` is never read or changed.
  - Only the user starts the sign-in: "Connect Google Drive" in the Mac settings runs `rclone config create` with the same
    settings file and environment. A failure or a cancellation restores the previous file.
  - The recovery key leaves the Keychain only by an action of the user on the Mac: the export in the settings (a `0600` file
    or the clipboard) or `--backup-export-key` in a Terminal window.
    The web client gets `keyExportConfirmed`, never the key or its ID.
  - Deletes go to the Drive trash (`--drive-use-trash=true`). Rotation touches only `<root>/backups/`, never `<root>/sessions/`.
  - A missing encryption key is not replaced when the user has exported one, a chat has a cold session, or
    Drive already holds encrypted archives (`keyRecreationRefused`).
- **Mediated SSH (`SSHTargetRule`, `RoleAddOn.ssh`, 2026-12-31):**
  - Project settings declare explicit targets (`user`, `host`, `keyName` inside `~/.ssh/`, optional `port`; max 16 per project, unique by `(user, host)`). Reserved filenames (`config`, `known_hosts*`, `authorized_keys*`, `environment`, `rc`, `*.pub`, case-insensitive for APFS) and symlinks escaping `~/.ssh` are rejected.
  - Activated **only** by the chat-only `RoleAddOn.ssh` toggled manually in an interactive chat on Mac or Web (same composer add-on menu as `mail`/`userChrome`, when the project has valid `sshTargets` and shell + network under `nono`; never project defaults, handoff proposals, handoff plans, scheduled runs, or autonomous workers). `addSSHTargets` settings proposals can also be approved on Web (showing `user@host[:port]` and the remote-execution warning, without `keyName`). Automatically cleared from chat/draft state when prerequisites disappear.
  - Each valid target compiles to an `intercept` route on `/usr/bin/ssh` (no `allow_direct_exec_bypass`, stripped `SSH_AUTH_SOCK`/`SSH_ASKPASS*`/`LD_*`/`DYLD_*`): `network: {"allow_all": true}`, `fs_read_file: [keyPath, workerKnownHostsPath]` (no route-only Seatbelt allow rules on `~/.ssh` — verified in `nono v0.83.0` spike; `~/.ssh`, other keys, and project `.env*` stay closed), and `argv_prepend` pinning all forwarding/proxy/control/TTY options (`BatchMode=yes`, `ConnectTimeout=15`, `ServerAliveInterval=15`, `ServerAliveCountMax=3`, `StrictHostKeyChecking=yes`, `UserKnownHostsFile="<workerKnownHostsPath>"`, `IdentitiesOnly=yes`, `IdentityAgent=none`, `RequestTTY=no`, `EscapeChar=none`, `User`, `HostName`, `Port`, `-i <keyPath>`, ending with `--` so post-host flags are never parsed locally).
  - Host keys are extracted per target from `~/.ssh/known_hosts` into `worker/ssh-known-hosts/<hash>` (cached by `~/.ssh/known_hosts` `mtime`). Encrypted private keys (detected from public header without decrypting), missing keys, or missing `known_hosts` entries skip the target and emit a deduplicated `sshNotice` banner.
  - Supported clients in v1: `ssh <user>@<host> <command>` and macOS `/usr/bin/rsync` (`openrsync`). `scp`, `sftp`, GNU `rsync -l`, and passphrase-protected keys are out of scope. Agent instructions advise staging piped data via `$TMPDIR` instead of piping two mediated commands directly.
  - Compatible with `Project.allowedDomains` (route raw TCP runs alongside the session proxy); an SSH target is explicitly documented as a remote execution and data-egress channel outside `commandInspection` and `allowedDomains`. Mid-flight revocation stops the process group and leaves no stray mediated `ssh` process.
- **Direct Remote surface (2026-12-30; reserved now, the server ships later):** the Direct Tailscale
  server, its supervised `tailscale serve` child and `direct-admin.sock` belong to the Switchboard
  host process, outside `nono`, like the existing mobile remote. Agents get no new grant.
  - `direct-admin.sock` lies in the app data folder, which is closed to agents (invariant 4). Only
    the user, for example over SSH with `scripts/direct-pair-code.sh`, can ask it for a pairing code.
  - `SwitchboardBridge.app` runs on the MacBook, outside `nono`, and links neither `AppCore` nor SQLite.
- **Project & development env files (2026-11-21, 2026-11-30, 2026-12-25):** `.env` and
  `.env.<suffix>` are denied across all granted roots via anchored Seatbelt regexes in
  `unsafe_macos_seatbelt_rules` (both session and mediated command sandboxes); `.env.example`,
  `.env.sample`, `.env.template` stay open. Developer reads (never writes) project-local `.env`,
  `.env.local`, `.env.development*`, `.env.test*` unless disabled in Project Settings (no settings
  proposal). Since 2026-12-25, Claude's `Read` tool follows the same rule under `nono`: Claude's CLI
  gets no static `.env` rules in that case because its rules cannot express "only this folder";
  `permission()` (`closesEnvFile`) and Seatbelt decide. Added folders and `node_modules` stay closed
  to file tools, and `Write`/`Edit` are refused for every `.env*` file. Seatbelt is the real barrier
  for CLI `Read` inside the project (Seatbelt does not separate `node_modules` from the project;
  only file tools close it).
- **Provider tokens inside access sets (2026-12-25):** `~/.cache/huggingface/token`,
  `~/.cache/huggingface/stored_tokens`, and `~/.huggingface/token` are in `protectedHomePaths` and
  closed by literal Seatbelt rules in the session and in every mediated command when a grant
  contains them (`deniedSecretFiles`, part of `plan.authority`), even when the `python` set opens
  the cache folder around them.
- **Attachment read parity, XDG, missing roots, skills, Codex login shell:**
  - Attachment read parity grants read-only access to `dropped-files` and `mobile-photos` (never app
    data root).
  - XDG isolation sets `XDG_CONFIG_HOME`/`XDG_STATE_HOME` for `nono` and unsets them inside the
    provider via `/usr/bin/env -u ...`.
  - Missing explicit folders are omitted from `nono` (never widened to parent) and diagnosed in chat.
  - `ProjectSkills` links validated project skills (filtered by `ProjectSkills.descriptiveKeys`)
    from an app-owned read-only link folder.
  - Shared skills (2026-12-30) are read-only by default for every sandboxed chat, without
    `extra_roots`: `~/.agents/skills`, `~/.claude/skills`, `~/.codex/skills` and the folders their
    direct links point to (`SkillCatalog.sharedSkillReadRoots`; planner input `includeSharedSkills`,
    disabled for isolated tool-less generation runners). Missing folders are skipped. A target is
    refused when it is or contains the home folder, `~/.claude`, `~/.codex` or `~/.agents`, when it
    lies inside `~/.claude` or `~/.codex` outside `skills`, or when it overlaps the app data root,
    the boundary state or `protectedPaths`. `.env*` files in these folders stay closed under `nono`.
    Claude's file tools read them through `ClaudeLaunchPolicy.isSharedSkill`; `Write`/`Edit` stay
    denied.
  - Codex under `nono` passes `-c allow_login_shell=false` with clean base PATH so shims stay first.
  - **Agent zsh startup (`AgentZshEnvironment`, 2026-12-25):** Switchboard materializes a read-only
    `ZDOTDIR` at `~/Library/Application Support/Switchboard-sandbox/agent-zdot/` (granted `.read`
    under `nono`, outside every agent-writable root, invariant 4) for Claude, Codex, and
    Antigravity (both under `nono` and on native/Operator paths). Its startup files relay any
    readable user dotfiles without modifying `~/.zshenv` or `~/.zshrc` and enable
    `setopt NULL_GLOB PIPE_FAIL NO_BG_NICE`. Under `nono`, `.zshenv` also refuses `git am`/`git apply` with a piped
    patch (2026-12-30, "Known gaps" in `providers-and-gaps.md`).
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
- **No shell for shell-off ACP workers (`denyShellExecution`, 2026-12-26):** a chat worker whose role
  has the shell off (`Reader`, the Overview coordinator) and every `ACPGenerationRunner` worker get
  Seatbelt `(deny process-exec* …)` rules for `sh`, `bash`, `zsh`, `dash`, `csh`, `tcsh`, `ksh` and
  Homebrew `bash`/`zsh`/`fish` with their Cellar targets (`ExternalSandboxPlan.shellDenyRules`). They
  are last in the session rules, and `deny shell exec` is part of `plan.authority`.
  - Other interpreters stay executable (`python3` runs the MCP relay), so `ACPIntegration.decide`
    (`shellOff`) and the read-only grants stay necessary. An approved project MCP server that starts
    through a shell script does not start in such a worker.
  - Never on for Claude (its launcher is a zsh script) or Codex (shell off is an approximation there).
- **Grant provenance & teardown:** `GrantOrigin` (`Project.grantOrigins`) records `addedAt`,
  `source`, optional `chatID` and `reason` (metadata only, invariant 1), shown in Project Settings
  and audited by `access-review`. `ProcessGroupTerminator` snapshots and terminates both the worker
  process group and separate-group descendants (verifying start times before `SIGKILL`).
- **Leftover mediated commands & shared sandbox files (`MediatedCommandReaper`, `SandboxSharedFiles`, 2026-12-31):**
  under `nono 0.83.0`, a mediated command (`gh`, `git`, `codesign`, `security`, `pgrep`) runs
  outside the session sandbox as a direct child of the `nono run` supervisor in its own process
  group while the session holds only a shim under `/private/tmp/nono-tool-sandbox-<supervisor PID>-*/shims/`.
  When a background task or turn stops in Antigravity, Claude, or Codex, the shim exits while `nono`
  leaves the mediated command running, and Seatbelt refuses signals from the session. Instead of
  widening Seatbelt signal rules, the host app runs `MediatedCommandReaper.sweep` (`stopAbandoned`,
  passes at `0 s`, `1 s`, and `4 s`): it snapshots the supervisor's direct children in the plan's
  mediated command set whose process group equals their PID, confirms across two snapshots (`250 ms`
  apart) that no live session shim matches the command (basename, start time `<=` command start
  time, trailing arguments), and terminates confirmed groups via `ProcessGroupTerminator.terminate(group:)`.
  `SandboxSharedFiles.write` serializes concurrent `ExternalSandboxPlan.materialize()` and
  `AgentZshEnvironment.materialize()` calls across workers (including `AutonomyVerificationRunner`)
  so parallel starts do not fail with `EPERM` on shared zsh startup files.
- **Git worktree & 3-stage autonomous verification (`AutonomyVerificationRunner`, `AutonomyProtectedPaths`, 2026-12-26):**
  - Host `git` calls pass `-c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.sshCommand=false -c core.pager=cat -c credential.helper= -c filter.*.clean= -c filter.*.smudge= -c diff.*.textconv=` with `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`, and `GIT_OPTIONAL_LOCKS=0`.
  - Host `AutonomyGit.remoteMain` (user decision 2026-12-28; Switchboard host process only, never inside an agent sandbox) invokes `git ls-remote --refs origin refs/heads/main` with the hardened flags plus `-c credential.helper= -c credential.https://github.com.helper=<Apple-signed git-credential-osxkeychain | osxkeychain>`, `GIT_TERMINAL_PROMPT=0`, `GIT_ALLOW_PROTOCOL=https`, user `HOME`, and a hard 15s timeout.
  - Autonomous verification runs in 3 separate `nono` sandboxes compiled from live project settings before each stage, executing scripts materialized by the host from `git archive <baseSHA>` into `watchdog/verify-scripts/<baseSHA>/` (`0700`): V1 (candidate tests: no network, no `apple-signing`, no `github`, no writes to `.build/verification/` or `build/`), V2 (clean build & sign: `apple-signing`, no `github`, no candidate tests), V3 (publish after 10-minute soak: mediated `github` only here).
  - V1 checkouts (2026-12-29): `runTests` and `runWebChecks` use warm slots with fixed paths, `<caches>/autonomy-verify-slots/<projectHash>/slot-<n>` (`maxVerifySlots`, one `flock` each), and a disposable copy when none is free. The grants of V1 do not change. The host makes the files equal to the candidate tree, follows no link, and wipes `.build` and `.swiftpm-cache` after any failure. The slot state is in the data folder, which is closed to V1. Known gap: V1 may write to `~/Library/Caches/Switchboard`, so the `.build` of a passed run is not proof against hostile code.
  - Web checks (approved plan of 2026-12-28): `runWebChecks` is V1 with `node` and one more read-only grant, `<mainRepo>/Web/node_modules`, linked into the copy after both lockfiles match. A change of `Web/` alone goes through the queue in `Stage.webBuild` (`node`, `--block-net`, no `apple-signing`, no `github`). That stage runs candidate code (Vite, Vitest) with write access to the repository, because the queue needs it; the `.git/config` and hooks check before V3 still applies. V3 follows without a restart or soak.
  - Before V3 runs `publish`, the host compares SHA-256 snapshots of `<mainRepo>/.git/config` and `<mainRepo>/.git/hooks/` against the pre-launch snapshot and refuses to publish on any mismatch.
- **Stored rights of a newer build fail closed (2026-12-24):** `AgentPermissionProfile` stays
  strictly typed. Only `AgentRole` decoding replaces a profile it cannot read, as a whole, with a
  read-only one (no network, shell, browser, connectors or cookies; approvals `blocked`), and an
  unknown legacy `AccessMode` reads as `.standard`. `AppStore` first copies the database to
  `metadata.sqlite.pre-downgrade-backup`; if the copy fails, the state is not opened.
