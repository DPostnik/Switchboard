# Prompt Budget Baseline — Wave 0 (2026-12-19)

- **Baseline Release:** `v1.2.0` (`03f32d5`, tag `pre-cleanup-2026-12-19`)
- **Measurement Scope:** Captured BEFORE any Wave 1–7 prompt, adapter, or `AGENTS.md` edits.
- **Deterministic Metric:** Exact UTF-8 bytes (`String.utf8.count`) and `ceil(bytes / 4)` estimated tokens (`(bytes + 3) / 4`), verified in Swift via `Tests/ContextCoreTests/PromptBudgetBaselineTests.swift` and live Python MCP `tools/list` queries.
- **Languages:** Both English (`EN`) and Russian (`RU`) are recorded (Switchboard ships full RU+EN copy; Cyrillic UTF-8 is ~1.7× larger in raw bytes than ASCII English).

---

## 1. Per-Section Breakdown (App-Owned Prompt Blocks & `AGENTS.md`)

| Section | EN Bytes | EN `ceil(B/4)` | RU Bytes | RU `ceil(B/4)` | Notes |
|---|---:|---:|---:|---:|---|
| `AgentAutonomy.instructions` | 11,661 | 2,916 | 20,137 | 5,035 | Sent to every chat/role today (10 subsections) |
| `SettingsProposalInbox.instructions` | 3,410 | 853 | 5,341 | 1,336 | Sent whenever external boundary / sandbox is active |
| `SettingsProposalInbox.boundaryCommandRule` | 488 | 122 | 767 | 192 | **Duplicate** inside `Claude.boundaryCommandInstructions` (Wave 1A-2) |
| `BrowserGuidance.antigravityUserChrome` | 2,554 | 639 | 3,277 | 820 | Antigravity only (`switchboard_user_chrome`) |
| `BrowserGuidance.antigravityBrowser` | 1,383 | 346 | 1,650 | 413 | Antigravity only (`switchboard_browser`) |
| `AntigravityToolGuidance.chats` (Developer normal, 22 tools) | 2,749 | 688 | 2,814 | 704 | Without `review_plan` |
| `AntigravityToolGuidance.chats` (`.all`, 23 tools w/ `planReview`) | 2,891 | 723 | 2,956 | 739 | Active `/cross-review` session |
| `AntigravityToolGuidance.chats` (Reader, 11 tools) | 1,186 | 297 | 1,243 | 311 | No diagnostics/host/mobile/backlog-write/app-state |
| `AntigravityToolGuidance.chats` (Routine operator, 7 tools) | 745 | 187 | 802 | 201 | Scheduled: chats + search + inspect + diagnostics |
| `AntigravityToolGuidance.chats` (Editor, 13 tools) | 1,428 | 357 | 1,485 | 372 | Reader + `backlogWrite` |
| `AntigravityToolGuidance.mail` (`allowWrites: true`, 6 tools) | 590 | 148 | 623 | 156 | With `.mail` add-on |
| `AntigravityToolGuidance.mail` (`allowWrites: false`, 4 tools) | 385 | 97 | 418 | 105 | Read-only connectors |
| `ClaudeIntegration.boundaryCommandInstructions` | 1,343 | 336 | 2,186 | 547 | Includes 488 B EN / 767 B RU duplicate `boundaryCommandRule` |
| `ClaudeIntegration.delegationInstructions` | 1,080 | 270 | 2,027 | 507 | Sent whenever `profile.subagentRole != nil` (Dev, Reader, RoutineOp) |
| `ClaudeIntegration.appChromeInstructions` | 3,652 | 913 | 5,782 | 1,446 | Boundary + `switchboard_user_chrome` |
| `ClaudeIntegration.userChromeInstructions` (legacy `--chrome`) | 1,445 | 362 | 2,458 | 615 | Removed in Wave 4A-1 |
| `ClaudeSkills.projectInstructions` | 186 | 47 | 276 | 69 | When project has `.agents/skills` or `.claude/skills` |
| `Codex.UserChromeConfiguration.instructions` | 2,417 | 605 | 2,417 | 605 | Currently EN-only; unified in Wave 3A-2 |
| Repository `AGENTS.md` (Switchboard repo) | 23,842 | 5,961 | — | — | English project rules (compressed in Wave 3B to ~14 KB) |

### `AgentAutonomy` Subsection Breakdown (10 Subsections)

| # | Subsection | EN Bytes | EN `ceil(B/4)` | RU Bytes | RU `ceil(B/4)` | Wave 3A-1 Target Bucket |
|---:|---|---:|---:|---:|---:|---|
| 1 | Autonomy in Switchboard | 1,429 | 358 | 2,821 | 706 | `core` |
| 2 | After a refusal in Switchboard | 2,309 | 578 | 3,906 | 977 | `core` (general) + shell/boundary addendum (SwiftPM/Postgres/`rm -rf`) |
| 3 | Browsers in Switchboard | 1,069 | 268 | 1,824 | 456 | `browsers` addendum (only when browser attached) |
| 4 | Heavy work in Switchboard | 2,272 | 568 | 3,928 | 982 | `heavyWork` addendum (only when `shell == .on`; Wave 1A-1 drops expired Dec 8 rule) |
| 5 | Copyable text formatting | 493 | 124 | 959 | 240 | Interactive `core` (omitted in scheduled jobs) |
| 6 | Switchboard chat references | 458 | 115 | 692 | 173 | `switchboardTools` (`inspect_chat` / chat tools attached) |
| 7 | Switchboard state (`--app-state`) | 698 | 175 | 1,028 | 257 | `switchboardTools` (only when `appState` capability enabled) |
| 8 | Handoff to a new chat | 1,171 | 293 | 1,994 | 499 | `switchboardTools` (only when `handoff` / `handoffPlan` attached) |
| 9 | Project backlog | 752 | 188 | 1,197 | 300 | `switchboardTools` (only when `backlogRead` attached) |
| 10 | Answer format in Switchboard | 992 | 248 | 1,770 | 443 | `core` (plain-text question clause trimmed for headless jobs) |
| | **Total (incl. 9 `\n\n` separators)** | **11,661** | **2,916** | **20,137** | **5,035** | |

---

## 2. Assembled Profile Totals Across All 3 Adapters (External Boundary Active)

> Note: Under the active external boundary (`enforcesAuditRoles == true`), `Routine operator` runs with `audit = false` (`AgentPermissionSupport.running`), so Claude includes `boundaryCommandInstructions` and `settingsProposalInstructions`.

### 2A. Antigravity (`ACPIntegration.systemPromptAppend`)

| Profile | App Injection EN | App Injection RU | + Switchboard `AGENTS.md` (EN) |
|---|---:|---:|---:|
| **All-On Developer** (boundary + browser + userChrome + chats[22] + mail[rw]) | **22,357 B** (5,590 tok) | **33,852 B** (8,463 tok) | **46,199 B** (11,550 tok) |
| All-On Developer + `/cross-review` (`planReview`, chats[23]) | 22,499 B (5,625 tok) | 33,994 B (8,499 tok) | 46,341 B (11,586 tok) |
| **Minimal Reader** (boundary + browser + chats[11], no mail) | **17,646 B** (4,412 tok) | **28,377 B** (7,095 tok) | 41,488 B (10,372 tok) |
| Minimal Reader (with read-only mail) | 18,033 B (4,509 tok) | 28,797 B (7,200 tok) | 41,875 B (10,469 tok) |
| **Minimal Routine operator** (scheduled + boundary + browser + chats[7], no mail) | **17,205 B** (4,302 tok) | **27,936 B** (6,984 tok) | 41,047 B (10,262 tok) |
| Minimal Routine operator (with read-only mail) | 17,592 B (4,398 tok) | 28,356 B (7,089 tok) | 41,434 B (10,359 tok) |
| **Minimal Editor** (boundary + chats[13], no browser/mail) | **16,503 B** (4,126 tok) | **26,967 B** (6,742 tok) | 40,345 B (10,087 tok) |

### 2B. Claude (`--append-system-prompt`, App-Owned Part)

| Profile | App Injection EN | App Injection RU | + Switchboard `AGENTS.md` (EN) |
|---|---:|---:|---:|
| **All-On Developer** (boundary + delegation + appChrome + proposals + projectSkills) | **21,342 B** (5,336 tok) | **35,759 B** (8,940 tok) | **45,184 B** (11,296 tok) |
| **Minimal Reader** (boundary + delegation + proposals) | **17,500 B** (4,375 tok) | **29,697 B** (7,425 tok) | 41,342 B (10,336 tok) |
| **Minimal Routine operator** (scheduled + boundary + delegation + proposals) | **17,500 B** (4,375 tok) | **29,697 B** (7,425 tok) | 41,342 B (10,336 tok) |
| **Minimal Editor** (boundary + proposals, no delegation) | **16,418 B** (4,105 tok) | **27,668 B** (6,917 tok) | 40,260 B (10,065 tok) |

### 2C. Codex (`developerGuidance` Raw & `applicationGuidance` Chunked Payload)

Codex splits developer guidance into `<= 1,800 B` chunks under `turn/start` `additionalContext` (`switchboard_guidance_NNNN`) with a replacement notice and per-chunk SHA-256 header (`[Switchboard guidance <sha256>, part i/N]`).

| Profile | Raw Guidance EN | Chunked Values EN (`chunks`) | Chunked JSON EN | Raw Guidance RU | Chunked Values RU (`chunks`) | Chunked JSON RU |
|---|---:|---:|---:|---:|---:|---:|
| **All-On Developer** (boundary + userChrome) | 17,490 B (4,373 tok) | **18,727 B** (4,682 tok, **10 ch**) | 19,495 B (4,874 tok) | 27,897 B (6,975 tok) | **30,210 B** (7,553 tok, **16 ch**) | 31,354 B (7,839 tok) |
| **Minimal** (Reader / RoutineOp / Editor, boundary) | 15,072 B (3,768 tok) | **16,200 B** (4,050 tok, **9 ch**) | 16,890 B (4,223 tok) | 25,479 B (6,370 tok) | **27,674 B** (6,919 tok, **15 ch**) | 28,740 B (7,185 tok) |

With Switchboard `AGENTS.md` (`23,842 B`): Codex All-On Developer EN total = **42,569 B** (`10,643 tok`) using chunked values (**41,332 B** raw).

---

## 3. MCP Tool Schemas (`tools/list`) & Server `initialize.instructions`

Measured directly from the bundled Python MCP servers (`compact JSON`, `separators=(",", ":")`):

| MCP Server & Mode | Tool Count | `tools/list` Bytes | `ceil(B/4)` | `initialize.instructions` (EN / RU) |
|---|---:|---:|---:|---|
| `switchboard_chats` — All-On Developer (Switchboard repo, no `planReview`) | 22 | 23,372 B | 5,843 | 0 B / 0 B |
| `switchboard_chats` — All-On Developer + `/cross-review` (`planReview`) | 23 | 25,057 B | 6,265 | 0 B / 0 B |
| `switchboard_chats` — Reader (interactive, generic repo) | 11 | 11,299 B | 2,825 | 0 B / 0 B |
| `switchboard_chats` — Routine operator (scheduled, generic repo) | 7 | 5,364 B | 1,341 | 0 B / 0 B |
| `switchboard_browser` — All (`eval` + `upload` + `import=any`) | 16 | 13,503 B | 3,376 | 1,105 B / 1,891 B |
| `switchboard_browser` — Minimal (`import=none`, no `eval`/`upload`) | 15 | 12,570 B | 3,143 | 1,105 B / 1,891 B |
| `switchboard_user_chrome` — Paired extension | 11 | 16,973 B | 4,244 | 1,117 B (EN-only) |
| `switchboard_mail` — Read-write (`--allow-writes`) | 6 | 4,299 B | 1,075 | 69 B (EN-only) |
| `switchboard_mail` — Read-only | 4 | 2,805 B | 702 | 69 B (EN-only) |
| **All-On Developer MCP Total (4 servers, normal 55 tools)** | **55** | **58,147 B** | **14,537** | **2,291 B EN / 3,077 B RU** |

> **Provider Loading Difference:** Antigravity lazy-loads MCP schemas to disk (`<appDataDir>/mcp/<serverName>/`) and injects only tool names plus Switchboard's compact `AntigravityToolGuidance` / `BrowserGuidance` cheat-sheets (`~7.3 KB` EN vs `~58.1 KB` full JSON schemas). Claude and Codex eagerly include the full `tools/list` JSON schemas at session start.

---

## 4. Scripted 20-Turn `AgentModelContext` Baseline

Before Wave 1B, `AgentModelContext.instructions(...)` is appended unconditionally on every turn (`20 / 20` turns):

| Adapter & Model Profile | 1-Turn EN | **20-Turn EN** | 1-Turn RU | **20-Turn RU** | Wave 1B Target (1/20 unchanged) |
|---|---:|---:|---:|---:|---:|
| **Antigravity** (`gemini-4-neon`, default) | 1,204 B (301 tok) | **24,080 B** (6,020 tok) | 2,130 B (533 tok) | **42,600 B** (10,650 tok) | −95.0% (`1,204 B` EN / `2,130 B` RU) |
| Antigravity (`gemini-4-neon`, `useSubagents=true`) | 1,484 B (371 tok) | **29,680 B** (7,420 tok) | 2,685 B (672 tok) | **53,700 B** (13,425 tok) | −95.0% |
| **Claude** (`claude-fable-5-2`, delegates by default) | 1,334 B (334 tok) | **26,680 B** (6,670 tok) | 2,397 B (600 tok) | **47,940 B** (11,985 tok) | −95.0% (`1,334 B` EN / `2,397 B` RU) |
| Claude (`claude-opus-4-7`, plain) | 1,100 B (275 tok) | **22,000 B** (5,500 tok) | 1,941 B (486 tok) | **38,820 B** (9,705 tok) | −95.0% |
| **Codex** (`gpt-6.2-astra`, delegates by default) | 1,339 B (335 tok) | **26,780 B** (6,695 tok) | 2,402 B (601 tok) | **48,040 B** (12,010 tok) | −95.0% (`1,339 B` EN / `2,402 B` RU) |
| Codex (`gpt-6.2-sol`, plain) | 1,096 B (274 tok) | **21,920 B** (5,480 tok) | 1,937 B (485 tok) | **38,740 B** (9,685 tok) | −95.0% |

---

## 5. Criterion 3 Feasibility Check (Evaluated Before Wave 1)

| Criterion 3 Target | Wave 0 Baseline (EN) | Projected Post-Wave-1+3 Savings | Verdict |
|---|---|---|---|
| **20-turn `AgentModelContext` >= 80%** | 21,920–29,680 B | **95.0%** (unchanged 20 turns) / **90.0%** (with 1 compaction/switch) | **PASS — achievable** |
| **Minimal roles (`Reader` / `Editor` / `RoutineOp`) app-injection >= 35%** | AGY: 16,503–17,646 B<br>Claude: 16,418–17,500 B<br>Codex: 16,200 B chunked | **~36%–46%** across all 3 adapters (pruning unattached `heavyWork`, `browsers`, `switchboardTools` addenda + shell-only rules in `SettingsProposalInbox` for `shell == .off`) | **PASS — achievable** (design note below) |
| **All-On Developer app-injection >= 15%** | AGY: 22,357 B<br>Claude: 21,342 B<br>Codex: 18,727 B chunked | AGY: **~15.5%–18.8%** (`~3.5–4.2 KB`)<br>Claude: **~21.6%** (`~4.6 KB`, incl. Wave 1A-2 −488 B + unified `BrowserGuidance`)<br>Codex: **~17.4%** (`~3.25 KB`, 10→8 chunks) | **PASS — achievable** (tight on AGY; keep Wave 3A-1+3A-2 dedup disciplined) |
| **All-On Developer + Switchboard `AGENTS.md` >= 20%** | AGY: 46,199 B<br>Claude: 45,184 B<br>Codex: 42,569 B | **~28%–32%** (app-injection savings + `AGENTS.md` 23.8 KB → ~14 KB) | **PASS — achievable** |

**Design Notes Recorded for Wave 3:**
1. To clear `>= 35%` cleanly on `Reader` and `Editor` without cutting safety rules, Wave 3A-1 should also omit shell-only rules (`gitBoundaryRule`, `keychainItemRule`, `boundaryCommandRule`, ~1.6 KB EN) from `SettingsProposalInbox` when `shell == .off`, and omit interactive-only `AgentAutonomy` clauses (`handoff`, `backlog`, `appState`, `copyable`) when those tools are not attached (e.g. scheduled `Routine operator`).
2. Criterion 3 percentages are evaluated against app-owned prompt injection (and `+ AGENTS.md`), while MCP `tools/list` schemas (`58.1 KB` across 55 tools) are tracked separately in §3 (and will additionally drop when `install_mobile_app` is removed in Wave 5A).
3. No threshold revision is needed before starting Wave 1.
