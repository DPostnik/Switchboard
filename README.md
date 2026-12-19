# Switchboard

A native macOS workspace for working with AI agents across local projects, conversations, and recurring tasks. Built with SwiftUI and AppKit around the Codex App Server, Claude Code CLI, and Antigravity CLI (ACP).

**Version 1.2.0, built from source** ([changelog](CHANGELOG.md)). Start with any supported agent; each new chat names its agent and role. This is an independent personal project, not an official OpenAI, Anthropic, or Google application.

![Switchboard code conversation](media/code-workspace.png)

*Actual application views rendered with synthetic demo content. This is a UI preview, not evidence of a live model run. [Capture provenance](guides/demo.md#captures-and-provenance).*

## Why I built it

Over the last six months I moved from Cursor to daily work with agents in Claude and OpenAI’s apps. I currently prefer OpenAI’s products, but I wanted an interface I could shape around my own projects and routines, with room to change the underlying agent later.

I also kept running into usage limits. That led me to investigate context management and build my own workspace. **Measured resource savings and interchangeable agents are development goals, not promises of this preview.**

## What you can try

- **Fix code in a project folder.** Open a folder, start a chat, inspect tool activity, respond to approval requests, and read the result. Conversations, drafts, queued follow-ups and unread replies stay organized by project.
- **Keep several conversations going.** Each chat has its own turn, queue and Stop control. A failed or uncertain request is not automatically resent.
- **Work with Codex, Claude Code, or Antigravity.** Choose the agent, model, and role (`Reader`, `Editor`, `Developer`, `Routine operator`, `Operator`) per chat. Restricted roles run inside an external OS sandbox (`nono`, see [PERMISSIONS.md](PERMISSIONS.md)); Claude chats show sub-agents live, can use `.claude/agents` and claude.ai connectors, and any interactive agent can optionally drive your own Chrome through the paired Switchboard Chrome extension (`switchboard_user_chrome`).
- **Read files from answers.** Links to project files open in a side preview that can expand to the whole window; files can be dropped anywhere on a chat.
- **Read a website with an agent.** The optional Switchboard browser runs a separate Chrome for Testing with a profile per chat. Agents read pages as element trees with stable refs, act by ref, take screenshots, upload project files and extract compact card data. Site sign-ins come from a manual login or an explicit cookie import from your Chrome. Try the local Workshop Watch fixture before using real sites.
- **Repeat a task while your Mac is awake.** Create an app-owned scheduled job for Codex, Claude Code, or Antigravity. Each run opens a chat you can read and continue; the run history keeps outcomes. Closing the window keeps the app running; quitting stops the scheduler.
- **Inspect usage without guessing.** Context estimates, reported token counts and account limits are separate. Missing measurements stay unknown. They do not prove a reduction in subscription usage.

The interface supports English and Russian. In **Settings → Язык / Language**, choose English and restart to apply it. Interface zoom scales the window for large displays. Projects and chats use the app’s own storage; existing desktop Codex or Claude conversations are not imported.

## Two reproducible examples

| Example | Task | Observable result |
| --- | --- | --- |
| [Code fix](guides/examples.md#1-fix-a-small-python-function) | Fix whitespace handling in a tiny Python function | Five acceptance tests pass; a one-line implementation change |
| [Browser routine](guides/examples.md#2-check-a-local-workshop-catalog) | Read two catalog pages and report newly available frontend workshops | First pass: W-101 and W-103; changed snapshot: W-104 is new |

Both use synthetic data and the Python standard library. The guide distinguishes local fixture verification from a live agent run. Agent responses and latency can vary.

![Workshop Watch local browser fixture](media/browser-catalog.png)

*Real Chrome capture of the included local fixture. [Setup, prompt and expected output](guides/examples.md#2-check-a-local-workshop-catalog).*

## Quick start

You need a Mac, a matching **Swift 6 / Xcode or Command Line Tools** installation, **Python 3.10+**, Git and internet access for the pinned test-only Swift dependency. The deployment target is macOS 14; validation so far is on Apple Silicon with macOS 26.6.2 and Xcode 27 / Swift 6.4. Intel and macOS 14 have not been tested.

```sh
git clone https://github.com/DPostnik/Switchboard.git
cd Switchboard
python3 --version
xcrun swift --version
zsh scripts/build-app.sh --release
zsh scripts/test.sh
open 'build/Switchboard.app'
```

The build creates an ad-hoc signed local app; without `--release` it is an unoptimized development build that rebuilds faster after an edit. It does not need an Apple Developer subscription, a DMG, Node.js or a model account. The build runner uses Python.

To **use agents**, install the [official Codex CLI](https://learn.chatgpt.com/docs/codex/cli), or have a supported ChatGPT/Codex desktop installation. To keep Codex independent of desktop app updates, run `zsh scripts/install-codex-cli.sh` (requires npm). Switchboard prefers this verified CLI in its own application support folder; without it, it discovers the desktop or system CLI. Codex is not bundled. On AC power, after a clean nightly suite, Switchboard stages newer stable npm releases separately and checks their protocol, account/model discovery and isolation in a temporary profile. Only a clean pass selects the tested binary for the next connection; the previous installation remains available. Open a disposable project folder, choose **Sign in**, and complete the separate ChatGPT sign-in. An account with Codex access and network access are required; normal account limits apply. Select an available model for the first run.

For **Claude Code**, install the [official Claude Code CLI](https://code.claude.com/docs). In Settings, **Sign in** opens the official `claude auth login --claudeai` in Terminal with the app's own profile; then choose **Check sign-in**. A Claude subscription is required. Your existing `~/.claude` login, settings and history are not used or copied.

Verified engine versions: Codex `0.158.0-alpha.2.1`, `0.159.0`, `0.159.2` and `0.160.0`; Claude Code `2.1.322`; Antigravity `1.5.26`. All protocols are evolving; a newer CLI is not automatically a verified replacement, and Codex archive summaries refuse unverified versions. [Build guide and troubleshooting](guides/building.md) · [Permissions model](PERMISSIONS.md) · [Validation scope](guides/validation.md).

## Optional integrations and boundaries

| Component | Current scope |
| --- | --- |
| Codex | Local engine, separate app home, external OS boundary (`nono`), streaming chat, tools and approval UI. Available models come from the engine/account. |
| Claude Code | Interactive chats and scheduled runs in a separate app profile with subscription sign-in, role-based permissions, external OS boundary (`nono`), claude.ai connectors (writes ask), Switchboard browser and optional paired Switchboard Chrome extension (`switchboard_user_chrome`). Context usage and plan limits are shown where the CLI reports them. |
| Antigravity (ACP) | Local pinned archive (`1.5.26`), role-based permissions, external OS boundary (`nono`), streaming chat, sub-agents, Switchboard browser and optional paired Chrome extension. |
| [Browser](BrowserRuntime/README.md) | Opt-in. Pinned Chrome for Testing 154 and Chrome DevTools MCP 1.10.1 with the app's own page tools; requires Node.js 22.12+. The app launches it with `/usr/bin/python3` (tested: 3.9.6). Install the pinned runtime, then enable Settings → Browser. Each chat gets its own profile and tab; a chat's idle browser quits after its last task tab closes. |
| [Scheduled jobs](design/SCHEDULED_JOBS.md) | App-owned Codex, Claude Code, and Antigravity schedules, run chats and run history. The app must stay open and the Mac awake. |
| [Web client / PWA](Web/README.md) | Remote access from phone or browser synced through your own Supabase project: read and continue chats, answer approvals, manage handoff plans, and receive Web Push notifications. |
| [Mobile companion](Mobile/README.md) | Experimental native iPhone app synced through your own Supabase project. **Phasing out (2026-12-16): no new features**; superseded by the [Web client / PWA](Web/README.md). Needs Xcode signing and extra setup; not needed for the Mac quick start. |

Archive summaries make additional model requests and consume allowance. Context percentages are estimates; browser RPC timings are not billing measurements. Unknown outcomes stop for review instead of triggering automatic retries.

## Data and permissions

Private state lives in `~/Library/Application Support/Switchboard/`: metadata, the dedicated Codex home and Claude profile, conversations, schedules and optional browser profiles/checkpoints. Agent requests still go to the configured provider; this is not an offline model. The optional mobile integration has its own data path and setup.

Switchboard does not copy your existing Codex or Claude credentials. Project permissions and approval requests still apply. Review the scope before approving a command. Never publish the application data directory, auth files, raw conversations or browser profiles. Use the synthetic examples for screenshots and issue reports.

## Next

This source preview includes screenshots and written examples. A recorded walkthrough is deferred.

- Verify onboarding and build steps on a separate Mac and more supported OS versions.
- Compare browser approaches on repeatable tasks; report coverage and failures alongside timings.
- Validate agent interoperability with task-quality checks and provider-reported usage before making savings claims.
- Consider signed/notarized distribution separately from this source preview.

## Feedback

[Open a GitHub Issue](https://github.com/DPostnik/Switchboard/issues/new/choose) for a reproducible bug or a concrete workflow you tried. Include macOS/chip, Swift and Codex/Claude Code versions, the relevant demo step and redacted error text. Please review screenshots for account names, private project names and local paths. Issue templates are included in this repository.

## License

[MIT License](LICENSE) — Copyright (c) 2026 Daniil Postnik. Third-party components retain their own licenses.

---

[Build guide](guides/building.md) · [Examples](guides/examples.md) · [Screenshot notes](guides/demo.md#captures-and-provenance) · [Checks and limitations](guides/validation.md) · [Project direction](design/VISION.md)

Public reader documentation lives in `guides/`, design notes in `design/`, the version in `VERSION` and user-visible changes in `CHANGELOG.md`. The ignored `docs/` directory contains local development notes and is not required to build or try these examples.
