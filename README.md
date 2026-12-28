# Switchboard

Personal, native macOS workspace (SwiftUI/AppKit) for working with AI coding agents across local projects, chats, and recurring jobs. Supports **Codex** (App Server), **Claude Code** (CLI), and **Antigravity** (ACP) with dedicated app-owned state under `~/Library/Application Support/Switchboard/` (bundle ID `local.daniil.switchboard`; `~/.codex` and `~/.claude` are never copied or mutated).

Verified engine versions are pinned in code and enforced by `AgentVersionPolicy` (see [AGENTS.md](AGENTS.md)): Codex `0.160.0` ([CodexProtocolCompatibility.swift](Sources/CodexAdapter/CodexProtocolCompatibility.swift)), Claude Code `2.1.355` ([ClaudeModels.swift](Sources/ClaudeAdapter/ClaudeModels.swift)), and Antigravity `1.6.2` / `1.5.26` ([AntigravityProfile.swift](Sources/ACPAdapter/AntigravityProfile.swift)).

## Build, Run, Restart, and Version

**Requirements:** macOS 14+ (validated on Apple Silicon, macOS 26.6.2, Xcode 27 / Swift 6.4), matching Swift 6 toolchain, Python 3.10+, Git, zsh. Node.js 22.12+ is needed for `Web/` and the optional `BrowserRuntime/`.

```sh
zsh scripts/build-app.sh             # debug build (default, faster after edits)
zsh scripts/build-app.sh --release   # optimized build (releases, packaging, perf)
open 'build/Switchboard.app'         # launch ad-hoc signed app bundle
```

- **Install & restart:** changes to app code must be installed and followed by one app restart (`request_app_restart` MCP tool, or `zsh scripts/request-app-restart.sh` outside the sandbox). See [guides/app-restart.md](guides/app-restart.md) and [AGENTS.md](AGENTS.md) for the full build/install/publish rules.
- **Versioning:** [VERSION](VERSION) holds the latest release (`1.2.0`). `python3 scripts/app-version.py` adds one patch step per first-parent commit since that release; `scripts/build-app.sh` and the Web build stamp that version automatically. Releases are cut with `zsh scripts/release.sh X.Y.Z` on user request only; user-visible changes go under `## [Unreleased]` in [CHANGELOG.md](CHANGELOG.md).

## Verification and Checks

- **Verification queue (shared checkout):** serializes builds, live verification, and publication in `.build/verification`. Full reference in [scripts/verification-README.md](scripts/verification-README.md); standing workflow rules in [AGENTS.md](AGENTS.md).
  ```sh
  python3 scripts/verify-project.py status
  python3 scripts/verify-project.py wait --title "Task title"
  python3 scripts/verify-project.py submit-files --title "Task title" --files path/a path/b --run
  ```
- **Native tests:** run affected or targeted suites via `scripts/test.sh` (runs Python contract checks + Swift Testing; full log in `.build/local-build/test-last.log`):
  ```sh
  zsh scripts/test.sh --changed --paths FILE...
  zsh scripts/test.sh --filter QueueTests
  zsh scripts/test.sh --critical
  zsh scripts/test.sh                  # full suite (toolchain or broad cross-module changes)
  ```
- **Offline Python suites:**
  ```sh
  python3 -B scripts/test-verification.py
  python3 -B -m unittest discover -s Tests/BrowserRuntime -p 'test_*.py'
  ```
- **Web client:**
  ```sh
  cd Web && npm test && npm run build
  ```

## Main Parts

- **Overview & coordinator:** `Overview` (`⌃⌘1`) and `Chats` (`⌃⌘2`) modes; category tiles with one-by-one review, project pages, and a cross-project Overview coordinator that inspects projects and prepares work without mutating other chats.
- **Handoff cards & plans:** `prepare_handoff` and `create_handoff_plan` launch new chats or multi-step plans with explicit model/effort selection, optional auto-advance, and `replaces` for unlaunched cards.
- **Archive:** searchable chat archive with auto-archive for finished chats, restore-on-send, and isolated archive summaries.
- **Roles & permissions:** five roles (`Reader`, `Editor`, `Developer`, `Routine operator`, `Operator`), per-project access sets/folders/Keychain items, `nono` external OS boundary, and user-approved settings proposals ([PERMISSIONS.md](PERMISSIONS.md)).
- **Scheduled jobs:** app-owned local scheduler for Codex, Claude Code, and Antigravity with run chats and history while the app stays open and the Mac is awake ([design/SCHEDULED_JOBS.md](design/SCHEDULED_JOBS.md)).
- **Web & phone access:** static React/Vite PWA synced through Supabase Realtime with live streaming replies, approvals, handoff plans, and Web Push ([Web/README.md](Web/README.md)); native `Mobile/` iPhone app is phased out.
- **Browsers:** opt-in isolated Chrome for Testing per chat ([BrowserRuntime/README.md](BrowserRuntime/README.md)) and optional paired user Chrome extension ([UserChromeExtension/README.md](UserChromeExtension/README.md), [UserChromeRuntime/README.md](UserChromeRuntime/README.md)).

## Repository Map

| Path | Role |
| --- | --- |
| `Sources/AgentContract/` | Foundation-only typed contract for agent integrations, approvals, and events |
| `Sources/AppCore/` | Persistence (SQLite), permissions, scheduler, remote sync, and core models |
| `Sources/AppTranscript/` | Normalized local transcript snapshots and Markdown/transcript parsing |
| `Sources/CodexAdapter/`, `Sources/ClaudeAdapter/`, `Sources/ACPAdapter/` | Provider adapters for Codex App Server, Claude Code CLI (and coding worker), and Antigravity (ACP) |
| `Sources/AppUI/`, `Sources/AppMain/` | SwiftUI/AppKit UI, app orchestration, and executable entry point |
| `Sources/FringeProtocol/`, `Sources/CSQLite/` | Vendored Fringe protocol types and SQLite C shim |
| `BrowserRuntime/`, `UserChromeRuntime/`, `UserChromeExtension/` | Isolated Chrome for Testing MCP adapter and paired Chrome extension + native host |
| `ChatDirectoryRuntime/`, `MailRuntime/` | App-owned MCP servers for chat directory/backlog/handoffs (`switchboard_chats`) and mail |
| `SandboxRuntime/`, `NonoRuntime/` | External-boundary MCP relay (`mcp_host.py`/`mcp_relay.py`) and pinned `nono` helper lock |
| `Web/`, `supabase/`, `Mobile/` | Switchboard Web PWA, Supabase SQL migrations, and phased-out native iOS Xcode project |
| `Skills/` | Bundled app skills |
| `scripts/` | Build, test, verification queue, versioning, release, and nightly automation scripts |
| `Tests/` | Swift tests (`AppCoreTests/`, `AppUITests/`, `TestSupport/`, `Fixtures/`) and `BrowserRuntime/` Python tests |

## Documentation

- [AGENTS.md](AGENTS.md) — agent workflow rules, commit/publish flow, testing, restart, and localization (also included by [CLAUDE.md](CLAUDE.md))
- [PERMISSIONS.md](PERMISSIONS.md) — permission model, channels, invariants, and topic guides in `guides/permissions/`
- [scripts/verification-README.md](scripts/verification-README.md) — verification queue, release slot, install lease, and publication lifecycle
- [guides/building.md](guides/building.md) — prerequisites, first agent session, and build troubleshooting
- [guides/app-restart.md](guides/app-restart.md) — agent-requested app restart protocol
- [guides/renaming.md](guides/renaming.md) — how to rename the app: files, checks, and manual steps
- [guides/examples.md](guides/examples.md) — synthetic local examples (code fix and Workshop Watch browser fixture)
- [Web/README.md](Web/README.md) — web client setup, environment variables, and Vercel deployment
- [BrowserRuntime/README.md](BrowserRuntime/README.md) — isolated Chrome for Testing setup and browser tool contract
- [design/VISION.md](design/VISION.md), [design/AGENT_CONTRACT.md](design/AGENT_CONTRACT.md), [design/SCHEDULED_JOBS.md](design/SCHEDULED_JOBS.md) — architecture and design notes
- [CHANGELOG.md](CHANGELOG.md) — user-visible changes; [LICENSE](LICENSE) — MIT License

Local development notes live in the gitignored `docs/` directory and are not tracked in the repository.
