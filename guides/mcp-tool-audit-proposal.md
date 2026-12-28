# Switchboard MCP Tool & Instruction Audit and Consolidation Proposal

- **Date:** 2026-12-28
- **Scope:** All Switchboard chat roles (13 role/mode profiles) and all app-owned MCP servers (`switchboard_chats`, `switchboard_browser`, `switchboard_user_chrome`, `switchboard_mail`), plus per-adapter system prompts (`Claude`, `Codex`, `Antigravity`).
- **Decision Baseline (2026-12-28):** Deliver audit and proposal first; combine tool consolidation and MCP isolation; migrate Coordinator instructions and callers directly without temporary aliases once approved.
- **Reproducible Measurement:** `python3 -B scripts/audit-mcp-tools.py` (compact UTF-8 JSON bytes, `ceil(bytes / 4)` estimated tokens).

---

## 1. Executive Summary

Switchboard currently defines **79 distinct tools** across its four app-owned MCP servers (**77,641 B / ~19,411 tokens** of compact `tools/list` JSON schemas, plus **2,567 B** of MCP `initialize.instructions`). Because `switchboard_chats` grew to **46 tools** (including 18 Coordinator-only control/archive tools) and several roles inherit MCP servers or prompt sections they never use, interactive and autonomous chats pay substantial per-session overhead:

| Role / Profile | Current Tools | Current Schema Bytes (`tok`) | Proposed Tools | Proposed Schema Bytes (`tok`) | Schema Reduction |
|---|---:|---:|---:|---:|---:|
| **Coordinator (Overview)** | **54** | **47,769 B** (11,943) | **17–18** | **~16,400–17,100 B** (~4,180) | **-66% to -68% tools, -65% bytes** |
| **Operator (Switchboard repo, all-on)** | **60** | **65,635 B** (16,409) | **45–47** | **~44,000 B** (~11,000) | **-22% to -25% tools, -33% bytes** |
| **Developer (Switchboard, Antigravity + CW)** | **41** | **41,116 B** (10,279) | **32–33** | **~30,800 B** (~7,700) | **-20% to -22% tools, -25% bytes** |
| **Developer (generic, Claude/Codex)** | **38** | **38,388 B** (9,597) | **29–30** | **~28,300 B** (~7,075) | **-21% to -24% tools, -26% bytes** |
| **Editor (generic repo)** | **15** | **17,893 B** (4,474) | **11** | **~13,100 B** (~3,275) | **-27% tools, -27% bytes** |
| **Reader (generic, browser + RO mail)** | **31** | **32,219 B** (8,055) | **24–25** | **~24,800 B** (~6,200) | **-20% to -23% tools, -23% bytes** |
| **Routine operator (scheduled, generic)** | **16** | **14,654 B** (3,664) | **12–13** | **~11,500 B** (~2,875) | **-19% to -25% tools, -22% bytes** |
| **Autonomy backlog worker (no secrets)** | **24** | **22,503 B** (5,626) | **2–3** (or +12 if browser kept) | **~1,900–2,860 B** (~500–715) | **-88% to -92% tools (no browser)** |
| **Autonomy fix worker (Switchboard repo)** | **12** | **10,954 B** (2,739) | **2** | **~1,402 B** (~351) | **-83% tools, -87% bytes** |

On **Coordinator**, removing `switchboard_browser`, isolating unused `switchboard_chats` capabilities, collapsing 18 control/archive tools into 2–3 action tools, and removing redundant/contradictory prompt blocks saves **~36–39 KB (~9,000–9,750 tokens)** per session without adding extra round trips to any common workflow.

---

## 2. Current Inventory (Measured Baseline)

### 2.1 MCP Servers (`tools/list` + `initialize.instructions`)

| Server | Mode / Variant | Tools | `tools/list` Bytes | Est. Tokens | `initialize.instructions` (EN) | Source |
|---|---|---:|---:|---:|---:|---|
| `switchboard_chats` | All capabilities enabled | 46 | 41,139 B | 10,285 | 0 B (recipe only for chat-search) | `ChatDirectoryRuntime/server.py` |
| `switchboard_browser` | All (`allow_eval=true`) | 16 | 15,210 B | 3,803 | 1,450 B (363 tok) | `BrowserRuntime/server.py` |
| `switchboard_browser` | Restricted (`allow_eval=false`) | 15 | 14,212 B | 3,553 | 1,450 B (363 tok) | `BrowserRuntime/server.py` |
| `switchboard_user_chrome` | All operations | 11 | 16,983 B | 4,246 | 1,117 B (280 tok) | `UserChromeRuntime/server.py` |
| `switchboard_mail` | Read-only (`connectors == .read`) | 4 | 2,815 B | 704 | 0 B | `MailRuntime/server.py` |
| `switchboard_mail` | Read/write (`.mail` add-on / Operator) | 6 | 4,309 B | 1,078 | 0 B | `MailRuntime/server.py` |

### 2.2 `switchboard_chats` Breakdown by Capability Group (46 tools, 41,139 B)

| Capability Flag | Tools | Bytes | Tool Names |
|---|---:|---:|---|
| `coreChats` (`--snapshot`) | 2 | 1,043 B | `list_chats` (660), `read_chat` (383) |
| `search` (`--index`) | 3 | 2,535 B | `search_chats` (1,521), `chat_outline` (389), `read_messages` (625) |
| `inspect` (`--root`) | 1 | 2,062 B | `inspect_chat` (2,062) |
| `diagnostics` + `hostLog` + `hostRestart` | 3 | 1,947 B | `project_diagnostics` (430), `app_log` (959), `request_app_restart` (558) |
| `handoff` (`--handoff-inbox`) | 2 | 2,475 B | `list_projects` (410), `prepare_handoff` (2,065) |
| `handoffPlan` (`--handoff-plans`) | 2 | 4,313 B | `create_handoff_plan` (3,045), `complete_handoff_step` (1,268) |
| `crossReviewStart` + `planReview` | 2 | 2,732 B | `start_cross_review` (1,537), `review_plan` (1,195) |
| `backlogRead` + `backlogWrite` | 4 | 4,167 B | `list_backlog` (1,469), `add_backlog_item` (896), `update_backlog_item` (949), `close_backlog_item` (853) |
| `appState` (`--app-state`) | 6 | 4,716 B | `list_scheduled_jobs` (734), `get_scheduled_job` (614), `get_project_settings` (663), `usage_summary` (1,139), `query_capability_ledger` (1,141), `get_account_limits` (425) |
| `scheduleWrite` (`--schedule-control`) | 2 | 3,225 B | `create_scheduled_job` (1,584), `update_scheduled_job` (1,641) |
| `codingWorker` (`--coding-worker`) | 1 | 1,208 B | `run_coding_worker` (1,208) |
| `chatArchive` (`--chat-archive`) | 2 | 1,389 B | `archive_chat` (898), `unarchive_chat` (491) |
| `chatControl` (`--chat-control`) | 16 | 9,062 B | `send_chat_message` (821), `stop_chat` (489), `continue_chat` (606), `set_chat_model` (572), `list_pending_access_requests` (443), `decide_access_request` (607), `launch_handoff` (631), `launch_plan` (674), `pause_plan` (466), `resume_plan` (490), `set_plan_auto_advance` (451), `append_plan_step` (715), `update_plan_step` (735), `advance_plan_step` (545), `queue_plan` (649), `dequeue_plan` (376) |

### 2.3 Role × MCP Matrix (All 13 Profiles)

| Role / Profile | `switchboard_chats` | Other Attached MCPs | Total Tools | Total Schema Bytes | Est. Tokens |
|---|---:|---|---:|---:|---:|
| Coordinator (Overview) | 39 (33,557 B) | `switchboard_browser` (no eval, 15) | 54 | 47,769 B | 11,943 |
| Operator (Switchboard repo, all-on) | 27 (29,133 B) | `browser` (16), `user_chrome` (11), `mail` RW (6) | 60 | 65,635 B | 16,409 |
| Developer (Switchboard, Antigravity + CW) | 25 (25,906 B) | `browser` (16) | 41 | 41,116 B | 10,279 |
| Developer (generic, Claude/Codex) | 22 (23,178 B) | `browser` (16) | 38 | 38,388 B | 9,597 |
| Editor (generic repo) | 15 (17,893 B) | none | 15 | 17,893 B | 4,474 |
| Reader (generic, default browser + RO mail) | 12 (15,192 B) | `browser` (no eval, 15), `mail` RO (4) | 31 | 32,219 B | 8,055 |
| Routine operator (scheduled, generic) | 1 (442 B) | `browser` (no eval, 15) | 16 | 14,654 B | 3,664 |
| Routine operator (scheduled, Switchboard) | 2 (1,402 B) | `browser` (no eval, 15) | 17 | 15,614 B | 3,904 |
| Chat search chat | 6 (5,392 B) | none | 6 | 5,392 B | 1,348 |
| Autonomy backlog worker (no secrets) | 8 (7,293 B) | `browser` (16) | 24 | 22,503 B | 5,626 |
| Autonomy fix worker (Switchboard repo) | 12 (10,954 B) | none | 12 | 10,954 B | 2,739 |
| Coding worker (Claude sub-run) | 1 (442 B) | none | 1 | 442 B | 111 |
| Wakeup audit (strict Reader) | 0 (0 B) | none | 0 | 0 B | 0 |

### 2.4 Prompt & Instruction Bloat Findings

1. **`CoordinatorNote.systemPrompt`** (`Sources/AgentContract/AgentValues.swift`): **5,993 B (1,499 tok)** — enumerates all 18 chat/plan/archive tool names individually and duplicates parameter rules already enforced in schemas.
2. **Claude Coordinator receives `ClaudeIntegration.delegationInstructions()` (1,080 B)** because `AgentRoleCatalog.preset(reader)` sets `subagentRole = reader` -> `policy.delegation == true`. This directly contradicts `CoordinatorNote.systemPrompt` ("do not give it to subagents even when a delegation instruction asks for it").
3. **Coordinator receives `SettingsProposalInbox.instructions(shellEnabled: false)` (~1,900 B)** across all three adapters, even though Coordinator is a strict Reader with no project writes and no shell.
4. **Coordinator receives `switchboard_browser` + browser instructions** (`BrowserGuidance.antigravityBrowser()` 1,383 B on Antigravity, `AgentAutonomy.browsers()` ~460 B on all adapters, `BrowserRuntime` `initialize.instructions` 1,450 B) because `AgentRole.profile(..., coordinator: true)` clears `scratch` and `connectors`, **but leaves `result.browser = .app` inherited from `Reader`**.
5. **`AntigravityToolGuidance.antigravityChatDirectory`** generates **39 lines (~4,500 B)** for Coordinator (already past its documented 4,400 B ceiling for `.all`).
6. **`UserChromeRuntime/server.py` `tool_schema()`** repeats the exact same **423-byte boilerplate description** on all 11 tools (**4,653 B wasted**), and exposes `leaseId` in `status` and `list` schemas even though neither takes a lease.

---

## 3. Bugs & Unintended Exposures Found During Audit

| # | Finding | Where | Impact |
|---|---|---|---|
| B1 | **Coordinator inherits `browser: .app`** | `Sources/AppCore/AgentRoles.swift:66-72` | Attaches 15 `switchboard_browser` tools (14,212 B) + 1,450 B MCP instructions + browser prompt blocks to every Coordinator turn. |
| B2 | **`autonomy-fix-worker` receives cross-chat read tools AND backlog write tools** | `Sources/AppUI/WorkspaceModel+ChatDirectory.swift:32,48` | `allowWrites` only checks `!autonomousBacklog` instead of `!isAutonomousWorker`, and `snapshot`/`index`/`root` are only stripped when `scheduled == true`. Gives fix workers 12 tools (10,954 B) instead of 2 (`project_diagnostics`, `app_log`). |
| B3 | **`autonomy-backlog-worker` receives 6 cross-chat read tools and (when no secrets) 16 `switchboard_browser` tools** | `Sources/AppUI/WorkspaceModel+ChatDirectory.swift:48`, `Sources/AppCore/AgentRoles.swift:154` | Gives headless single-task backlog workers 24 tools (22,503 B) instead of 2–3 (`project_diagnostics`, `list_backlog`, optional `app_log`). |
| B4 | **`complete_handoff_step` (1,268 B) attached to every interactive chat** | `Sources/AppUI/WorkspaceModel+ChatDirectory.swift:52` | Exposed to Coordinator, Operator, Developer, Editor, Reader even when the chat is not an active step of any handoff plan. |
| B5 | **`start_cross_review` (1,537 B) attached to Coordinator & Reader** | `Sources/AppUI/WorkspaceModel+ChatDirectory.swift:26` | Coordinator does not author in-chat plans for cross-review. |
| B6 | **`browser_import_session` (804 B) stays in `tools/list` when `import_scope == 'none'`** | `BrowserRuntime/server.py:2045-2046` | `policy.hidden()` only hides `browser_eval`; `browser_import_session` is advertised and rejected only at call time. |

---

## 4. Consolidation & Isolation Proposal

### 4.1 Architectural Choice: Single `switchboard_chats` Process + Strict Capability Isolation vs Splitting Servers

We evaluated splitting `switchboard_chats` into 2–3 separate MCP servers (`switchboard_chats`, `switchboard_workspace`, `switchboard_coordinator`) versus keeping a single stdio process with strict role-based capability gates + consolidated tools:

| Criterion | Split into 2–3 MCP Servers | Single Process + Strict Capability Gates (Recommended) |
|---|---|---|
| Tool count & schema bytes sent to LLM | Identical (LLMs receive the union of all attached servers' `tools/list`) | Identical |
| Subprocess & `nono` relay overhead | +1–2 `/usr/bin/python3 -I` processes + relay sockets per chat (+40–80 ms startup, +25–40 MB RAM) | Zero extra processes or sockets |
| Adapter & `SwitchboardMCPServers` complexity | Must wire new server names across Claude `--mcp-config`, Codex TOML overrides, ACP `ExternalSandboxServer`, `ProjectMCPServers.reservedNames`, and Antigravity cheat-sheet headers | Reuses existing `ChatDirectory.Capabilities` and `SwitchboardMCPServers` |
| Isolation strength | Process-level separation per server | Flag-level separation per chat (`serverArguments` never passes unavailable flags/tokens) |

**Recommendation:** Keep **one** `switchboard_chats` process per chat, enforce strict per-role capability isolation at launch (fixing B1–B6), and combine that with **tool consolidation** inside `switchboard_chats`, `switchboard_user_chrome`, and `switchboard_browser`. Reserve separate MCP servers for distinct permission/runtime domains (already cleanly separated: `switchboard_chats`, `switchboard_browser`, `switchboard_user_chrome`, `switchboard_mail`).

---

### 4.2 Wave 1 — Coordinator Isolation & Control Consolidation (Highest ROI)

#### A. MCP & Prompt Isolation for Coordinator and Autonomous Workers
1. **Coordinator (`AgentRoles.swift`, `WorkspaceModel+ChatDirectory.swift`, `ClaudeIntegration.swift`, `ACPIntegration.swift`, `CodexClient.swift`):**
   - Set `result.browser = .off` in `AgentRole.profile(for:addOns:sharedRoots:coordinator:)` (`PERMISSIONS.md` §4 update required).
   - Gate `complete_handoff_step` to chats that are actually an active handoff plan step (not Coordinator, not standalone chats).
   - Exclude `start_cross_review` from Coordinator (and optionally Reader).
   - Omit `ClaudeIntegration.delegationInstructions()` when `coordinator == true` (removes active rule contradiction).
   - Omit `SettingsProposalInbox.instructions` when `coordinator == true` (Coordinator has no writable proposal inbox or shell).
2. **Autonomous workers (`WorkspaceModel+ChatDirectory.swift`, `AgentRoles.swift`):**
   - For `autonomy-fix-worker`: disable `snapshot`, `index`, `root`, and `backlog` — expose only `diagnostics` (+ `hostLog` in Switchboard repo, `--no-restart`). Drops 12 -> 2 tools (-87% bytes) and fixes backlog-write leak.
   - For `autonomy-backlog-worker`: disable `snapshot`, `index`, `root` (expose `diagnostics`, `backlogRead`, optional `hostLog`), and evaluate defaulting `browser = .off` in `backlogWorkerProfile` unless the task explicitly needs UI verification.

#### B. Collapse 18 Coordinator Control + Archive Tools -> 3 Compact Tools (or 2)

`ChatDirectoryRuntime/chat_control.py` already routes all 16 control calls through one request-file mailbox keyed by `"action": name`. Consolidating the 16 `CHAT_CONTROL_TOOLS` + 2 `ARCHIVE_TOOLS` (**18 tools, 10,659 B**) into **3 action tools** (**3,604 B**, **-66% bytes**, **-15 tools**) keeps every common call single-step with zero extra round trips:

| Proposed Tool | Replaces (18 tools) | `action` Enum | Key Parameters | Measured Bytes (`Before -> After`) |
|---|---|---|---|---|
| **`control_chat`** | `send_chat_message`, `stop_chat`, `continue_chat`, `set_chat_model`, `archive_chat`, `unarchive_chat` (6) | `send`, `stop`, `continue`, `set_model`, `archive`, `unarchive` | `action*`, `chat_id*`, `reason` (req. except archive/unarchive), `text`, `interrupt_if_busy`, `model`, `effort`, `allow_unfinished_plan_step` | 3,877 B -> **1,314 B** (-66%) |
| **`control_access_request`** | `list_pending_access_requests`, `decide_access_request` (2) | `list`, `decide` | `action*`, `chat_id`, `request_id`, `decision` (`allow_once\|deny`), `reason` | 1,050 B -> **667 B** (-36%) |
| **`control_plan`** | `launch_handoff`, `launch_plan`, `pause_plan`, `resume_plan`, `set_plan_auto_advance`, `advance_plan_step`, `queue_plan`, `dequeue_plan`, `append_plan_step`, `update_plan_step` (10) | `launch_handoff`, `launch`, `pause`, `resume`, `set_auto_advance`, `advance`, `queue`, `dequeue`, `append_step`, `update_step` | `action*`, `reason*`, `proposal_id`, `plan_id`, `step_id`, `auto_advance`, `enabled`, `stop_active_step`, `continue_active_step`, `summary`, `after_plan_id`, `after_chat_id`, `priority`, `project`, `title`, `prompt`, `worktree`, `acceptance_criteria`, `model`, `effort`, `skipped` | 5,732 B -> **1,623 B** (-71%) |

- **Alternative (2 tools):** Fold `list_access_requests` + `decide_access_request` into `control_chat` (18 -> 2 tools, ~3,280 B total). Keeping `control_access_request` separate (3 tools) is slightly cleaner because `action=list` does not require `chat_id` or `reason`, and approval decisions stay visually distinct in transcripts and permission audits.
- **No temporary aliases:** Migrate `ChatDirectoryRuntime/server.py`, `ChatDirectoryRuntime/chat_control.py`, `Sources/AppCore/CoordinatorChatControlRequests.swift`, `Sources/AppCore/AntigravityToolGuidance.swift`, `Sources/AgentContract/AgentValues.swift` (`CoordinatorNote.systemPrompt`), and tests in one atomic change. Note: Swift handlers (`CoordinatorChatControlHandling.swift`, `CoordinatorPlanControlHandling.swift`, `CoordinatorAccessHandling.swift`, `ChatArchiveHandling.swift`) can keep their internal `Action` enum and map incoming request `action` values directly with minimal churn.

---

### 4.3 Wave 2 — All-Role `switchboard_chats` Consolidation

Applies across Coordinator, Operator, Developer, Editor, and Reader:

| Proposed Change | Replaces | Measured Bytes (`Before -> After`) | Affected Roles |
|---|---|---|---|
| **`manage_backlog_item`** (`action: add\|update\|close`) | `add_backlog_item`, `update_backlog_item`, `close_backlog_item` (3 -> 1) | 2,698 B -> **1,005 B** (-62%) | Coordinator, Operator, Developer, Editor |
| **`list_scheduled_jobs`** with optional `id` (+ `runs_limit`, `include_prompt`, `prompt_max_chars`) | `list_scheduled_jobs` + `get_scheduled_job` (2 -> 1), matching `list_backlog(item=...)` | 1,348 B -> **~820 B** (-39%) | Coordinator, Operator, Developer |
| **`save_scheduled_job`** (`action: create\|update`) | `create_scheduled_job` + `update_scheduled_job` (2 -> 1, nearly identical 14-field schemas) | 3,225 B -> **998 B** (-69%) | Operator |
| **Retire `read_chat`** | Redundant subset of `inspect_chat` and `read_messages` (already omitted from `AgentAutonomy` non-compact tool list) | 383 B -> **0 B** (-100%) | All interactive roles + chat-search |
| **Gate `complete_handoff_step`** | Expose only when chat belongs to an active handoff plan step | 1,268 B -> **0 B** on non-step chats | All interactive roles |

**Wave 2 savings:** -4 to -6 tools and **-3.4 KB to -5.8 KB** per interactive chat (on top of Wave 1).

---

### 4.4 Wave 3 — `switchboard_user_chrome` and `switchboard_browser` Cleanup

1. **`switchboard_user_chrome` (`UserChromeRuntime/server.py`):**
   - **Schema deduplication (zero API change):** Replace the repeated 423-byte description on all 11 tools with 1-sentence operation-specific descriptions (keep the shared safety rules in `initialize.instructions` and `BrowserGuidance.userChrome`), and omit `leaseId` from `status`/`list` schemas. Saves **~4,500 B (-26%)** immediately.
   - **Tab lifecycle consolidation (optional, 11 -> 7 tools):** Collapse `status`, `list`, `select`, `open`, `release` (5,269 B) into `switchboard_user_chrome_tab` (`action: status|list|select|open|release`, ~1,200 B). Keeps `read`, `find`, `screenshot`, `input`, `verify`, `upload` separate so `readOnlyHint`/`destructiveHint` annotations stay exact. Total `switchboard_user_chrome` drops from **16,983 B -> ~7,800 B (-54%)**.
2. **`switchboard_browser` (`BrowserRuntime/server.py`):**
   - **Hide `browser_import_session` (804 B)** in `policy.hidden()` whenever `import_scope == 'none'`.
   - **Retire or hide superseded legacy tools:** `browser_action` (797 B, superseded by `browser_input`), `browser_snapshot` (656 B, superseded by `browser_read`), and `browser_next` (1,108 B, rarely used; none of these three are even listed in `BrowserGuidance.browserSpecs`). Removing them cuts `switchboard_browser` from **16 -> 12–13 tools** and **15,210 B -> ~11,845 B (-22%)**.
3. **`switchboard_mail` (`MailRuntime/server.py`):**
   - Already lean (4 RO tools / 2,815 B; 6 RW tools / 4,309 B; 0 B `initialize.instructions`). **No consolidation needed.**

---

## 5. Direct Migration Map (No Temporary Aliases)

Each wave updates callers, instructions, docs, and tests together in one commit (or one wave per commit):

- **Wave 1 (Coordinator + Worker Isolation + Control Tools):**
  - `Sources/AppCore/AgentRoles.swift` (`coordinator` profile `browser = .off`)
  - `Sources/AppUI/WorkspaceModel+ChatDirectory.swift` (fix `isAutonomousWorker` isolation, gate `complete_handoff_step` & `start_cross_review`)
  - `Sources/ClaudeAdapter/ClaudeIntegration.swift` (omit `delegationInstructions` & `settingsProposalInstructions` for Coordinator)
  - `Sources/ACPAdapter/ACPIntegration.swift` & `Sources/CodexAdapter/CodexClient.swift` (omit `SettingsProposalInbox.instructions` for Coordinator)
  - `ChatDirectoryRuntime/server.py`, `ChatDirectoryRuntime/chat_control.py`, `ChatDirectoryRuntime/archive.py`
  - `Sources/AppCore/CoordinatorChatControlRequests.swift`, `Sources/AppCore/ChatArchiveRequests.swift`, `Sources/AppCore/ChatDirectory.swift`
  - `Sources/AppCore/AntigravityToolGuidance.swift`, `Sources/AgentContract/AgentValues.swift` (`CoordinatorNote.systemPrompt`), `Sources/AppCore/AgentAutonomy.swift`
  - `PERMISSIONS.md` (§4 Overview coordinator), `guides/permissions/channel3-tools.md`
  - Tests: `Tests/AppCoreTests/AntigravityToolGuidanceTests.swift`, `Tests/AppCoreTests/PromptBudgetBaselineTests.swift` (add Coordinator ceiling!), `Tests/AppCoreTests/PermissionsDocSyncTests.swift`, `Tests/AppUITests/OverviewCoordinatorTests.swift`, `Tests/AppUITests/AutonomyPlanQueueTests.swift`, `Tests/AppUITests/ChatDirectoryTests.swift`
- **Wave 2 (All-Role `switchboard_chats`):**
  - `ChatDirectoryRuntime/server.py`, `ChatDirectoryRuntime/backlog.py`, `ChatDirectoryRuntime/jobs.py`
  - `Sources/AppCore/AntigravityToolGuidance.swift`, `Sources/AppCore/AgentAutonomy.swift`, `Sources/AgentContract/AgentValues.swift`
  - `guides/permissions/channel3-tools.md`, `Tests/AppCoreTests/AntigravityToolGuidanceTests.swift`, `Tests/AppUITests/ChatDirectoryTests.swift`, `Tests/AppUITests/AutonomyBacklogTests.swift`
- **Wave 3 (`switchboard_user_chrome` + `switchboard_browser`):**
  - `UserChromeRuntime/server.py`, `UserChromeRuntime/test_transport.py`, `Sources/AppCore/BrowserGuidance.swift`, `BrowserRuntime/server.py`, `Tests/BrowserRuntime/*`

---

## 6. Decisions Needed Before Implementation

1. **Coordinator control tool split:** Approve **3 tools** (`control_chat`, `control_access_request`, `control_plan` — recommended for cleaner required fields & auditability) or **2 tools** (merge `control_access_request` into `control_chat`)?
2. **Server architecture:** Approve **single `switchboard_chats` process with strict per-role capability isolation** (recommended; zero extra Python processes/relay sockets) or split into a separate `switchboard_coordinator` MCP server?
3. **Wave scope:** Approve implementing **Wave 1 + Wave 2 + Wave 3** sequentially, or Wave 1 first?
4. **Legacy tool retirement:** Approve retiring `read_chat`, `browser_action`, `browser_snapshot`, and `browser_next` directly without aliases?
5. **`autonomy-backlog-worker` browser default:** Approve setting `browser = .off` by default for headless backlog workers (saving 16 tools / 15.2 KB), or keep `browser: .app` for UI backlog tasks?
