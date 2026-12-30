# Switchboard Web UX Inventory (Phase 1)

Complete inventory of all current `Web/` screens, responsive layouts (phone + desktop browser), user workflows, confirmed UX blockers, and open product decisions — prepared **before any Phase 2 redesign code**, aligned with [USER_WORKFLOWS.md](../guides/USER_WORKFLOWS.md).

> **Visual capture:** All 12 Web screens/states have been rendered against unmodified production `Web/src/styles.css` in Chromium at both **Phone (`390×844`)** and **Desktop (`1280×800`)** viewports (23 PNGs in `media/web-inventory/`). See §6 for the full visual gallery.

---

## 1. Shell Architecture, Routing & Breakpoints

- **Entry & Auth:** `Web/src/App.tsx` handles Supabase config errors, loading spinner, `SignIn`, and `Workspace` (`WorkspaceShell`).
- **Hash Routing (`Web/src/components/routing.ts`):**
  - `#/` (empty) → Home / Empty state (`view.kind === 'none'`)
  - `#/overview` (legacy alias `#/attention`) → `OverviewPage`
  - `#/new` → `NewChatForm`
  - `#/search` → `SearchForm`
  - `#/chat/<encoded-id>` → `ChatView`
  - Keeps browser history at most 1 level deep (`root -> current view`) so mobile back-swipe returns straight to root.
- **Responsive Breakpoints (`Web/src/components/Workspace.tsx`, `Web/src/styles.css`):**
  - **Desktop (`> 900px`):** Permanent collapsible left sidebar (`272px`) + main pane (`wide`). `ChatMinimap` shown along the transcript's left edge when container width `>= 720px` (`MINIMAP_MIN_CONTAINER_WIDTH_PX`).
  - **Tablet / Narrow (`<= 900px`):** Sidebar becomes an overlay drawer with `.scrim` backdrop (`narrow`). `useVisualViewportHeight` tracks virtual keyboard height.
  - **Phone (`<= 640px`):** `ComposerMenus` (`RoleMenu`, `ModelMenu`, `ChoiceMenu`) and `ChatContextMenu` switch from anchored popovers to full-width bottom sheets (`.composer-sheet` + `.sheet-backdrop`). `.dock` shrinks padding and applies `--mobile-bottom-space` safe-area inset.
  - **Phone Landscape (`<= 950px` and `<= 500px` height):** Compact keyboard-aware layout.
- **Themes & Languages:** 6 themes (`swiss-zinc`, `nordic-mist`, `dusk-paper`, `midnight-slate`, `forest-dusk`, `one-dark-pro` + system default), 2 languages (`ru`, `en`).

---

## 2. Complete Inventory of Current Web Screens & Overlays

| # | Screen / Surface | Primary File(s) | Route / Trigger | Desktop (`1280×800`) | Phone (`390×844`) | Key Gaps vs `USER_WORKFLOWS.md` |
|---|---|---|---|---|---|---|
| 1 | **Sign-In & Config Error** | `Web/src/components/SignIn.tsx`, `Web/src/App.tsx` | Unauthenticated or missing Supabase env | Centered `.card.narrow` form (Email, Password, Theme, Language, Sign In) | Full-width centered card | Functional; low friction. |
| 2 | **Home / Empty State** | `Web/src/components/Workspace.tsx`, `EmptyState.tsx` | `#/` (`view.kind === 'none'`) | Sidebar visible + centered empty state (`Обзор (N)`, `Новый чат`, `Найти в архиве`) | Toolbar + empty state (`Обзор (N)`, `Открыть чаты`, `Новый чат`, `Найти в архиве`) | Dead landing screen on phone; `USER_WORKFLOWS.md` §1 & §6 expect **Overview + Coordinator chat** as the primary home screen. |
| 3 | **Sidebar / Mobile Drawer** | `Web/src/components/Sidebar.tsx`, `VersionInfo.tsx` | Always on desktop; hamburger button on `<= 900px` | 272px left pane: MacCard, 3 nav rows, Favorites, expandable Project groups, Hidden projects, VersionInfo, bottom dock (Theme, Lang, Push, SignOut, Connection status) | Overlay drawer with same dense vertical stack | Cluttered on phone: standalone "Найти в архиве" row, inline project list instead of compact selector, bottom "На связи" server status + VersionInfo + Theme/Lang/Push/SignOut chrome instead of a dedicated Settings screen (`USER_WORKFLOWS.md` §6). |
| 4 | **Overview** | `Web/src/components/OverviewPage.tsx` | `#/overview` | Project filter chips row, notices, "Ждёт тебя" (Browser Help, Project Cards, Waiting Chats, Autonomy Decisions, PRs, "Важное" attention cards, Notices), project Metrics/Events/Routines, Auto-ready, Autonomy Events, In Progress, Done (10 + "Show all") | Same vertical stack; horizontal-scroll/wrapping project chips; dense cards | **No Overview Coordinator chat**; no focused 1-at-a-time Decisions modal; inline project chips take vertical space instead of dropdown; "Важное" surfaces items already resolved/absent on Mac (`USER_WORKFLOWS.md` §4 & §6). |
| 5 | **Chat — Active / Running** | `Web/src/components/ChatView.tsx`, `Composer.tsx`, `ChatMinimap.tsx` | `#/chat/<id>` | Toolbar (Title, Project, `Координатор` badge, `Не отвечать за меня` chip, timestamp + cloud expiry, Copy link), Transcript + Markdown/images + Audio jobs + `TurnProgressCard` + `WorkingRow` + `ChatMinimap` + `Composer` | Same toolbar (trailing controls crowd header), no minimap, `WorkingRow` shows noisy elapsed timer (`8м 30с`), `Composer` with Role/Model chips, Attach, Mic, Stop/Send | Noisy elapsed duration text (`8м 30с`); long-chat scroll jump bug after 2–3 scroll gestures; toolbar clutter on narrow widths (`USER_WORKFLOWS.md` §6). |
| 6 | **Chat — Blocking Handoff Card** | `Web/src/components/HandoffCard.tsx` inside `Dock.tsx` | Staged `prepare_handoff` on open chat | Dock card above composer: header + countdown + 5 `ChoiceMenu` chips + title input + 4-row prompt textarea + 4 checkboxes + hint + Dismiss/Launch buttons | **CRITICAL BLOCKER:** Card is **658px** tall; `.dock` reaches **820px** out of **844px**, crushing `.transcript-wrap` to **0px** and freezing chat scrolling | Cannot be collapsed or hidden without dismissing the proposal; completely unusable on phone (`USER_WORKFLOWS.md` §6). |
| 7 | **Chat — Multi-Step Handoff Plan Card** | `Web/src/components/HandoffPlanCard.tsx` | Active `chat.handoffPlan` in transcript | Collapsible section in transcript: header with progress/auto badges, spec path, 5s countdown banner, Auto-advance controls + review drawer, per-step inline Model/Effort/Add-on checkboxes, Stage Next, Cancel Plan | **HIGH FRICTION:** Auto-opens when paused or counting down; expanded 3-step card measures **800px** inside a **642px** transcript, with dense inline controls per step | Visually overwhelming on phone; inline per-step pickers + checkboxes create scroll fatigue; needs compact pill + focused sheet/drawer for step edits. |
| 8 | **Chat — Approval & Question Cards** | `Web/src/components/Dock.tsx` (`ApprovalCard`, `QuestionCard`) | Pending `approvals` or `interactions` (takes priority over `HandoffCard` in `Dock`) | Dock card above composer: `ApprovalCard` shows `<pre>` details + up to 4 buttons; `QuestionCard` shows scrollable radio options + "Other" textarea + Decline/Send | Stacks above composer in `.dock`; `QuestionCard` has `.action-scroll` cap, but `ApprovalCard` `<pre>` + wrapped 4 buttons + composer still eat 55–70% of viewport | Missing collapsible/minimize toggle when user needs to re-read transcript context before approving or answering. |
| 9 | **Chat — Queue List & Cross-Review** | `Web/src/components/Dock.tsx` (`QueueList`), `ChatView.tsx` (`CrossReviewCard`) | `chat.queue` items / `chat.crossReview` | `QueueList` (up to 3 rows + "+N more") above composer with inline edit/interrupt/remove; `CrossReviewCard` collapsible stage tracker in transcript | Same stacked above composer; `QueueList` hides desktop text label on interrupt button (icon-only) | Reasonable compactness, though 3 queued rows + composer consume ~320px on phone. |
| 10 | **New Chat Form** | `Web/src/components/NewChatForm.tsx` | `#/new` | Toolbar (`Новый чат`, locked project subtitle, Cancel) + EmptyState + Composer (Role, Model/Effort, Attach, Mic, Send) | Same; **no project picker in the form itself** — silently inherits `selectedProject` (often `super-wiki`!) | Confirmed bug (`USER_WORKFLOWS.md` §6): New Chat defaults unexpectedly to `super-wiki` because `Workspace.tsx` picks `selectedProject ?? newChatProjects[0]` and `NewChatForm` exposes no project dropdown. |
| 11 | **Archive Search Form** | `Web/src/components/SearchForm.tsx` | `#/search` | Toolbar (`Найти в архиве`, project subtitle, Cancel) + EmptyState + Composer with Project `ChoiceMenu`, Mic, Search button (spawns a read-only search agent chat!) | Same full-page form | Burns agent tokens + requires full-page navigation; `USER_WORKFLOWS.md` §1 & §6 call for a **0-token instant search icon/bar** instead of a standalone sidebar page. |
| 12 | **Global Banners, Context Menus & Bottom Sheets** | `Workspace.tsx`, `Sidebar.tsx` (`ChatContextMenu`), `ComposerMenus.tsx`, `Dock.tsx` (`DeliveryNotice`) | Reachability/restart/PWA banners; right-click or 450ms long-press on chat row; tapping Role/Model/Choice chips | Top banners stack inside `<main>`; menus open as positioned popovers | Bottom sheets (`.composer-sheet`) with backdrop for menus and chat actions (Keep active, Pin, Don't answer for me, Copy ID/Ref) | Chat actions on phone rely on discoverable-only 450ms long-press; multiple top banners can push toolbar/content down. |

---

## 3. User Workflows & Friction Analysis (Mapped to `guides/USER_WORKFLOWS.md`)

### Workflow A: Morning / Return Triage on Phone
- **Target (`USER_WORKFLOWS.md` §4 & §6):** Open phone → land directly on Overview → see `N Decisions waiting → Start Focus Review` + Return Digest + Active & Recent interactive chats + Coordinator chat within 10 seconds.
- **Current Web flow:**
  1. Opens to empty `#/` Home screen (`Выберите чат`) unless bookmarked directly to `#/overview`.
  2. Tap `Обзор (N)` → sees horizontal project chips, then nested subsections (`Помощь в браузере`, `Карточки проектов`, `Чаты`, `Решения автономности`, `Pull Requests`, `Важное`, `Уведомления`, `Авто-ready`, `События автономности`, `В работе`, `Готово`).
  3. **Friction:** No focused 1-at-a-time Decisions modal; no Overview Coordinator chat; "Важное" can show stale/Mac-resolved items; reading all sections requires heavy vertical scrolling.

### Workflow B: Steering Work & Checking Status via Coordinator on Phone
- **Target (`USER_WORKFLOWS.md` §6):** Overview Coordinator chat right on the mobile home screen alongside 0-token fast UI (search icon, project selector, status pills).
- **Current Web flow:** **Not supported.** There is no Overview Coordinator chat surface anywhere in `Web/`. Users must open individual project chats or wait until they are back on Mac.

### Workflow C: Reviewing & Launching a Handoff Proposal on Phone
- **Target (`USER_WORKFLOWS.md` §6):** Sleek collapsible non-blocking handoff pill; 1-tap launch or expand-to-edit without losing transcript scroll.
- **Current Web flow:**
  1. Open chat with a staged `prepare_handoff` card.
  2. `HandoffCard` renders inside `.dock` right above `Composer`.
  3. **Friction (Blocker):** On `390×844`, `.dock` expands to `820px` (`HandoffCard` `658px` + `Composer` `122px` + padding/gap), reducing `.transcript-wrap` to **`0px`**. User cannot read the message above or scroll the chat; the only way to dismiss the card is destructive (`Скрыть` / `dismissHandoff`).

### Workflow D: Monitoring & Adjusting a Multi-Step Handoff Plan on Phone
- **Target:** Glanceable progress pill (`1/3 · Auto` / `Paused`), 1-tap Pause/Resume, and a focused sheet when editing step models or approving auto-advance.
- **Current Web flow:**
  1. `HandoffPlanCard` lives at the bottom of the transcript column.
  2. Auto-opens whenever `countdown` or `pausedReason` is active (`useState(Boolean(!plan.finished && (plan.countdown || plan.pausedReason)))`).
  3. **Friction:** Expanded card renders spec path, countdown banner, auto-advance box, and every pending step with 2 dropdown chips + 3 checkboxes inline (`800px` tall for 3 steps on `390×844`). Opening `reviewMode` doubles the height with full `<pre>` prompts per step.

### Workflow E: Approving a Command or Answering an Agent Question on Phone
- **Target:** Fast 1-tap approve/answer while still able to glance at the last assistant message.
- **Current Web flow:** `Dock.tsx` shows `ApprovalCard` (priority 1) or `QuestionCard` (priority 2) above `Composer`.
- **Friction:** Neither card can be temporarily collapsed to inspect the transcript; `ApprovalCard` shows 4 buttons (`Отклонить`, `Разрешить на ход`, `Разрешить в чате`, `Разрешить один раз`) that wrap into 2–3 rows on narrow phones.

### Workflow F: Reading a Long Chat on Phone
- **Target:** Smooth scrolling through long transcripts without losing reading position.
- **Current Web flow:** `ChatView.tsx` manages scroll via `alignScroll()`, `ResizeObserver` (observing both `column` and `scroller`), `programmaticTop`, and `viewportAnchor` (`Web/src/components/chatScroll.ts`).
- **Confirmed Bug (`USER_WORKFLOWS.md` §6):** Slowly scrolling a long chat jumps back to the top after 2–3 scroll gestures.
  - **Code root cause candidates in `ChatView.tsx` (`L290-L390`) & `chatScroll.ts`:**
    1. `captureViewportAnchor` selects the first `[data-message-id]` with `bottom > scrollerTop`; during momentum scroll or dynamic height changes (image load, markdown/working row updates, virtual viewport resize on iOS address bar hide/show), `ResizeObserver` triggers `alignScroll()` which adjusts `scrollTop` and sets `programmaticTop`.
    2. When `programmaticTop` is within `2px` of `currentTop` on a subsequent `onScroll`, `onScroll` returns early **without updating `viewportAnchor`**, leaving a stale anchor near the top or earlier scroll position that snaps the viewport back on the next resize/tick.

### Workflow G: Starting a New Chat & Searching Archive
- **Target (`USER_WORKFLOWS.md` §1 & §6):** 1-tap New Chat with explicit project selector (never silently stuck on `super-wiki`); 0-token instant search icon/bar across active & archived chats.
- **Current Web flow:**
  1. `NewChatForm` (`Web/src/components/NewChatForm.tsx`) has **no project selector** — it uses `draftProject = newChatProjects.find(p => p.id === selectedProject) ?? newChatProjects[0]` (`Workspace.tsx` L184), which persists `switchboard.project` in `localStorage` and frequently defaults to `super-wiki`.
  2. `SearchForm` (`Web/src/components/SearchForm.tsx`) is a separate sidebar nav item (`Найти в архиве`) that starts an LLM search agent turn instead of instant 0-token filtering/search.

### Workflow H: Chrome, Settings & Status Indicators on Phone
- **Target (`USER_WORKFLOWS.md` §6):** Clean mobile sidebar/navigation; Theme, Language, Notifications, Logout, and Version info moved into a dedicated mobile Settings view; remove bottom "Server online / Mac connected" status bar and oversized bottom spacer; remove noisy elapsed timers (`8м 30с`) from chat view.
- **Current Web flow:** `Sidebar.tsx` permanently renders `MacCard` at top, `VersionInfo` + `.sidebar-dock` (Theme, Language, Push bell, Sign out, `На связи` status) at bottom, and `WorkingRow` renders `formatElapsed(elapsed)` (`8м 30с`) in every running chat.

---

## 4. Verified Chromium Layout Measurements (`390×844` Phone Viewport)

Measured directly in Chromium via `browser_eval` against unmodified `Web/src/styles.css` inside a `390×844` viewport:

| Scenario (`390×844`) | `.toolbar` | `.transcript-wrap` | Primary Card | `.composer-area` | `.dock` Total | Result |
|---|---:|---:|---:|---:|---:|---|
| **Chat + `HandoffCard`** | `48 px` | **`0 px`** | `658 px` (`HandoffCard`) | `122 px` | **`820 px`** (97% of viewport) | **Chat completely blocked**; `.chat` overflows vertically (`868 px`). |
| **Chat + expanded `HandoffPlanCard` (3 steps)** | `48 px` | `642 px` | `800 px` (`HandoffPlanCard`) | `122 px` | `154 px` | Expanded plan card is **125% of visible transcript height**; auto-opens on pause/countdown. |

---

## 5. Concrete UX Decisions Needed Before Phase 2 Code

Reply with short choices (e.g. `D1: 1, D2: 1, ...`) to lock Phase 2 scope:

- **D1. Handoff Card on Phone & Desktop (`HandoffCard.tsx`):**
  1. **(Recommended)** Replace the full dock form with a **1-line collapsible pill** (`Передача: <Title> · Claude · [Запустить] [Изменить]`) above the composer. Tapping `Изменить` opens a scrollable bottom sheet (phone) / modal or drawer (desktop) with project/model/prompt/worktree fields, leaving the transcript 100% scrollable at all times.
  2. Keep inline card on desktop, use collapsible pill + bottom sheet only on phone (`<= 640px`).

- **D2. Multi-Step Handoff Plan Card (`HandoffPlanCard.tsx`):**
  1. **(Recommended)** Default to a **compact sticky/inline pill** (`План 1/3 · Авто / Пауза · [Пауза/Продолжить] [Детали]`) that never auto-expands into an 800px block on phone; move per-step model/add-on editing into a dedicated sheet/modal.
  2. Keep current expandable card in transcript, but collapse by default on phone and hide per-step dropdowns behind an "Edit step" button.

- **D3. Approval & Question Cards (`Dock.tsx`):**
  1. **(Recommended)** Add a **collapse-to-pill toggle** on `ApprovalCard` and `QuestionCard` so the user can peek at the transcript on phone, and cap `ApprovalCard` `<pre>` height with internal scroll + sticky primary action buttons.
  2. Leave `ApprovalCard` and `QuestionCard` as-is in Phase 2 (focus only on handoff cards).

- **D4. Phone Home Screen & Overview Coordinator Chat:**
  1. **(Recommended)** Make `#/overview` the default landing view (eliminate the empty `Выберите чат` screen), add a **Coordinator chat tab/drawer** on Overview, and replace inline project chips with a compact project dropdown selector.
  2. Keep Overview status-only in Phase 2a and add Overview Coordinator chat in Phase 2b (requires Mac remote snapshot/command support for Coordinator chat if not yet exposed).

- **D5. Decisions UX on Overview:**
  1. **(Recommended)** Replace dense waiting sub-lists with a top banner (`N решений ждут → Начать разбор`) that opens a **1-at-a-time focused modal/sheet** with large typography, fast actions, and inline reply input (matching Mac `AutonomyDecisionsModalView`).
  2. Keep the current grouped Overview list and only tighten card density + fix the "Важное" Mac/Web mismatch.

- **D6. Mobile Navigation, Search & Settings Cleanup:**
  1. **(Recommended)** Apply all `USER_WORKFLOWS.md` §6 chrome cleanups together: move Theme/Language/Push/Version/Logout into a dedicated Settings sheet/page, remove bottom "Server online / Mac connected" bar, replace "Найти в архиве" sidebar item with a 0-token search icon/bar, add an explicit Project picker to `NewChatForm` (fixing the `super-wiki` default), and remove noisy elapsed duration (`8м 30с`) from `WorkingRow`.
  2. Split into two PRs: first Handoff cards + scroll-jump fix + New Chat project picker, second Navigation/Settings/Search overhaul.

- **D7. Phase 2 Rollout Order:**
  1. **(Recommended)** **Wave 1 (unblock phone immediately):** Collapsible Handoff/Plan pill + bottom sheet, long-chat scroll-jump fix, New Chat project picker, `WorkingRow` timer cleanup. **Wave 2 (Overview & Chrome):** Overview default landing, Decisions focus modal, Settings view, 0-token search bar, Overview Coordinator chat.
  2. Single combined PR for both waves.

---

## 6. Visual Gallery — All Current Web Screens (Phone `390×844` & Desktop `1280×800`)

All 23 screenshots are stored in `media/web-inventory/`.

### 1. Sign-In (`SignIn.tsx`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Sign-In Phone](../media/web-inventory/01-signin-phone.png) | ![Sign-In Desktop](../media/web-inventory/01-signin-desktop.png) |

### 2. Home / Empty State (`Workspace.tsx`, `#/`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Home Phone](../media/web-inventory/02-home-phone.png) | ![Home Desktop](../media/web-inventory/02-home-desktop.png) |

### 3. Mobile Sidebar Drawer (`Sidebar.tsx`, `<= 900px`)
![Mobile Sidebar Drawer](../media/web-inventory/03-drawer-phone.png)

### 4. Overview (`OverviewPage.tsx`, `#/overview`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Overview Phone](../media/web-inventory/04-overview-phone.png) | ![Overview Desktop](../media/web-inventory/04-overview-desktop.png) |

### 5. Active Chat — Running, Audio Job, Turn Progress & Minimap (`ChatView.tsx`, `Composer.tsx`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Active Chat Phone](../media/web-inventory/05-chat-running-phone.png) | ![Active Chat Desktop](../media/web-inventory/05-chat-running-desktop.png) |

### 6. Chat — Blocking Handoff Card (`HandoffCard.tsx` in `Dock.tsx`) — #1 Phone Blocker
| Phone (`390×844`) — `0 px` transcript visible | Desktop (`1280×800`) |
|---|---|
| ![Handoff Card Phone](../media/web-inventory/06-chat-handoff-phone.png) | ![Handoff Card Desktop](../media/web-inventory/06-chat-handoff-desktop.png) |

### 7. Chat — Multi-Step Handoff Plan Card (`HandoffPlanCard.tsx`)
| Phone (`390×844`) — `800 px` card | Desktop (`1280×800`) |
|---|---|
| ![Handoff Plan Phone](../media/web-inventory/07-chat-handoff-plan-phone.png) | ![Handoff Plan Desktop](../media/web-inventory/07-chat-handoff-plan-desktop.png) |

### 8. Chat — Command Approval Card (`Dock.tsx`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Approval Card Phone](../media/web-inventory/08-chat-approval-phone.png) | ![Approval Card Desktop](../media/web-inventory/08-chat-approval-desktop.png) |

### 9. Chat — Interactive Question Card (`Dock.tsx`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Question Card Phone](../media/web-inventory/09-chat-question-phone.png) | ![Question Card Desktop](../media/web-inventory/09-chat-question-desktop.png) |

### 10. Chat — Queue List & Cross-Review Card (`Dock.tsx`, `ChatView.tsx`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Queue & Cross-Review Phone](../media/web-inventory/10-chat-queue-phone.png) | ![Queue & Cross-Review Desktop](../media/web-inventory/10-chat-queue-desktop.png) |

### 11. New Chat Form (`NewChatForm.tsx`, `#/new`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![New Chat Phone](../media/web-inventory/11-new-chat-phone.png) | ![New Chat Desktop](../media/web-inventory/11-new-chat-desktop.png) |

### 12. Archive Search Form (`SearchForm.tsx`, `#/search`)
| Phone (`390×844`) | Desktop (`1280×800`) |
|---|---|
| ![Archive Search Phone](../media/web-inventory/12-archive-search-phone.png) | ![Archive Search Desktop](../media/web-inventory/12-archive-search-desktop.png) |
