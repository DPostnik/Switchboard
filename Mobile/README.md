# Switchboard for iPhone — native preview

> **Status (2026-12-16): Phasing out — no new features.**
> The native iPhone app (`Mobile/`) is being gradually retired in favor of the Web client / PWA (`Web/`). New feature development and feature-parity work have stopped; keep changes limited to critical fixes unless explicitly requested.

The 2026-09-27 decision is native SwiftUI first, backed by Supabase; evaluate it
for a week after the first working device installation. PWA is a possible later
replacement, not part of this implementation. A dedicated free Supabase project
was provisioned on 2026-09-27; public signup is disabled.

## Setup

1. Choose a Supabase project. Apply `supabase/migrations/202609270001_remote.sql` and then
   `supabase/migrations/202609280001_realtime.sql` and
   `supabase/migrations/202609280002_revision_continuity.sql` and
   `supabase/migrations/202609280003_photos.sql`,
   `supabase/migrations/202609280004_photo_retention.sql` and
   `supabase/migrations/202609280005_photo_cleanup_cron.sql` and
   `supabase/migrations/202609280006_chat_settings.sql`, then the file migrations
   (`202610180001_remote_files.sql`, `202610180002_remote_files_cleanup_cron.sql`) and
   `202611050001_remote_interactions.sql` once, in order, with its SQL editor. The migration uses Supabase Auth and PostgREST v1;
   it has no Supabase SDK dependency. Create a confirmed email/password Auth user.
   Disable public signup if the project is only for personal use.
2. In the Mac app, Settings → Advanced → Mobile access, enter the project HTTPS URL,
   **public publishable or legacy anon key**, and the Auth user's credentials.
   Never use `service_role` or a secret key. Choose projects in each project's
   settings → Phone, then explicitly enable access. Both devices use this same owner account.
3. Open `Mobile/ContextMobile.xcodeproj` in full Xcode. Select your development
   team in Signing & Capabilities and select the connected iPhone. Build and run.
   Enable Developer Mode on the phone if Xcode requests it. Signing/installation
   is separate from the unsigned simulator build script.
4. Sign in on the phone with the same project and Supabase Auth account.
5. Exercise the acceptance checks below before starting the week of observation.

Apple documents that a Personal Team provisioning profile expires after seven days:
https://developer.apple.com/help/account/basics/about-your-developer-account
Push notifications require the paid Apple Developer Program membership enabled on 2026-11-13. No hosting plan or domain is required.
Supabase RLS reference: https://supabase.com/docs/guides/database/postgres/row-level-security

## Device installation and re-signing

`zsh scripts/install-mobile.sh` builds the working copy for a generic iOS device
(this also works while the phone is locked), checks the signature and that the
profile lists the iPhone, and installs it over Wi-Fi with `devicectl`. Xcode reuses
a cached profile until it expires, so the script first moves a cached profile with
under 3 days left aside. Xcode then fetches a fresh 7-day profile (an Apple ID must
be signed in to Xcode → Settings → Accounts). If the build fails, the old profile
is put back. The expiry of the installed profile is recorded in
`~/Library/Logs/Switchboard/mobile-install/installed-expiry`.

`zsh scripts/install-mobile-resign.sh` installs the launchd job
`local.daniil.switchboard.mobile-resign` (`--uninstall` removes it). Every 6 hours
it runs `install-mobile.sh --scheduled`. That run does nothing until the installed
profile has under 3 days left. Then it builds committed `main` in a private
worktree under `~/Library/Caches/Switchboard/mobile-install/` and installs it. An
unreachable phone is retried on the next run, with a notification when less than
a day is left. Results and failures are posted as notifications; the last result
is in `~/Library/Logs/Switchboard/mobile-install/latest-status`.

## Build and verification

```sh
zsh scripts/build-app.sh
zsh scripts/test.sh
python3 scripts/test-mobile-database.py
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer zsh scripts/build-mobile.sh
```

The PostgreSQL test creates and removes its own temporary cluster. Set
`SWITCHBOARD_POSTGRES_BIN` to a working PostgreSQL bin directory when needed.
It never accesses an existing database. The checked-in iOS project includes the UI-test target. The generator is only for
initial scaffolding and refuses to overwrite an existing project; there are no
third-party dependencies.
A macOS Swift typecheck of shared views is useful but is **not** an iOS build.

## Data and execution contract

- Remote access starts disabled after each Mac launch. Enabling it explicitly
  processes the retained cloud queue. Only selected project identities/names,
  recent chat names/text and approval details are published. Message text can
  contain file paths. Mac attachment bytes, tool output and engine credentials
  are not synchronized. Photos explicitly sent from the phone are retained in
  the owner-scoped command queue and saved on the receiving Mac.
- Supabase Realtime replaces periodic REST polling on both devices. One private
  owner channel carries compact database notifications and Presence over outbound
  WebSockets (Phoenix JSON 1.0.0). A database transaction commits data and its
  notification together. Commands still use durable REST insertion/atomic claims.
- Initial/reconnect synchronization reads the bounded snapshot after subscription
  and replication readiness. Subsequent publications and reads transfer changed
  chats with monotonic database revisions and an authoritative chat order (which
  also removes deleted chats). Unchanged snapshots produce no notification.
  Streaming changes are coalesced at 350 ms; phone invalidations at 40 ms.
- History remains bounded: up to 20 recent chats. The snapshot carries 20 user/assistant
  messages per chat, clipped to 2,000 characters; the full text of a chat's latest 60 messages
  is read from `remote_web_messages` (see "Full messages on the phone" below).
  Snapshot JSON above 1 MiB is rejected by the database. The v1 full snapshot stays
  readable for older installed clients until both devices have been updated.
- Snapshots and commands remain until the explicit Delete cloud copy and queue
  action, deletion of the Auth user, or an owner-managed database cleanup.
  Disabling access does not delete cloud data. Removing a project from selection
  takes effect after the next successful publication; the Mac still rejects its
  commands immediately based on its local selection.
- Supabase session tokens live in this app's Keychain service. The Mac's remote
  configuration and durable command journal live under the dedicated app home.
  Codex and Claude credentials/state remain on the Mac.
  Disabling/re-enabling Mac access reuses the authenticated client for the same
  URL and public key during that app launch, avoiding another Keychain read.
  Token refresh clears the item's value before sending and updates it on success,
  preserving the item's access permissions instead of deleting/recreating it.
  An empty value restores as signed out, so an uncertain refresh is never replayed.
  Explicit sign-out still deletes the item. Choose Always Allow in the Mac's
  Keychain prompt to retain consent; ad-hoc app updates can require consent again.
- A UUID identifies each command. SQL atomically claims it once; a durable local
  intent journal is written before agent dispatch. Claims never expire back to
  pending. Transport ambiguity never triggers an execution retry. A stuck claim
  or uncertain send blocks later sends for that chat; control commands can still
  be claimed. Operator reconciliation is currently manual.
- New chat opens a project picker, including projects with no conversations, and
  submits the first message to `mobile:<command UUID>` using the existing `send`
  envelope. The Mac advertises `canCreateChat` per project; older hosts disable
  creation. The first command alone can create that app conversation ID. It is
  persisted with a Mac-created native session before the first turn; duplicate
  initial sends are rejected and later sends cannot recreate a deleted chat.
  Legacy creation uses the Mac's configured Codex model/route and the project's
  interactive default permissions; it is unavailable when the default agent is
  not Codex. Desktop selection and drafts stay unchanged. Older installed clients
  retain the v1 snapshot/queue contract.
- The phone receives the Mac's actual Codex model catalog and per-chat settings.
  New chats and the Chat settings button offer model selection, Ask for approval,
  Full access and Project default. These choices affect only that chat, from its
  next message; changing them never changes project defaults or answers a pending
  approval. Configuration is disabled while running, awaiting input or queued.
  Model changes use the selected model's default reasoning effort.
- Explicit `create` and `configure` commands carry immutable `settings` JSON and
  require the additive chat-settings migration. Older hosts reject these unknown
  actions instead of using different permissions. The Mac validates model IDs
  against its catalog and compares expected current settings/project defaults
  before accepting an update. A stale choice is rejected. A claimed or uncertain
  settings command blocks later work on that conversation; Stop/approval replies
  remain available. The phone preflights the settings capability before saving a
  delivery receipt. It reports queue acknowledgement separately from confirmed
  settings publication, and never retries an uncertain change.
- Stop carries the observed turn ID and cannot stop a newer turn. An accepted
  stop is shown as requested, not completed. Approval replies carry the exact
  pending request ID; unknown/stale requests fail closed. Truncated approval
  details cannot be approved from the phone.
- Approval handles are compared as UUID values, including PostgreSQL's lowercase
  representation. Pending chats take priority within the 20-chat snapshot limit.
  The phone pins the pending approval above the composer and disables both reply
  buttons after queue acknowledgement. A truncated request is rejected by the Mac even if a
  client bypasses the disabled Allow button. Structured questions and tool forms
  are answered as described in "Questions, working chats and add-ons" below;
  secret, oversized and link requests still require the Mac.
- Project permissions, native provider identity and existing chat route are
  preserved. A plain `send` refuses busy chats, pending interactions and existing
  desktop queues; `queue` and `interrupt` (below) are the explicit ways into a
  working chat. None of them change the selected desktop chat or its draft.
- Both clients are authenticated as the same owner. RLS isolates owners and
  insert policy checks the selected device/project. This is a personal owner
  model, not separate worker/mobile roles or organization membership.
- On external power the Mac requests prevention of idle system sleep. Display
  sleep and locking remain allowed. Lid closure, forced sleep and shutdown are
  not covered. Power-source notifications update the assertion without polling.
  Sleep suspends the connection; wake reconnects while access remains enabled.
- The phone connects while foregrounded and cancels networking/retries in the
  background. Cached history and drafts remain available. Transient inactive
  scenes (e.g. Control Center) do not repeatedly recreate the socket.
- Heartbeats check transport/authentication only. Missing replies close the socket;
  reconnect uses exponential backoff with jitter (0.8–30 seconds). Network return
  wakes a pending retry. There is no periodic REST fallback. Invalid authorization
  or private-channel configuration stops automatic retries and reports recovery.
- Server connection and Mac Presence are distinct. Presence is advisory and does
  not authorize commands or prove execution. Last-update age describes data, not
  host liveness. Disconnecting the phone never stops work on the Mac.
- Push delivery requires the optional APNs setup below. Background withdrawal is best effort.

## Remaining work before declaring the original plan complete

The preview handles **existing chats**, sends, Stop and allow/deny approvals.
The protocol and Mac side of question/form replies, queued and interrupt-and-send
messages and role add-ons exist (2026-11-05); the iPhone screens for them are
separate work. Full history pagination, per-device revocation, automated
retention and recovery UI are not implemented.
A submission with unknown delivery is retained on the phone and blocks additional
commands in its own chat (see "Interface refresh" below); this conservative behavior
needs a verified reconciliation flow before regular use. There is no automatic fallback to PWA or VPS execution.

## Acceptance checks on the actual Supabase project and iPhone

- Sign in both clients; verify another Auth owner cannot read or mutate their data.
- Send from the phone while another chat is selected on Mac; preserve its draft.
- Verify actual Codex and Claude project permissions and approval behavior.
- Test duplicate submission, stale approval and Stop for an older turn.
- Disconnect before/after insert, claim, local journaling and agent dispatch;
  restart both apps and confirm uncertain commands never rerun.
- Test offline Mac, disabled access, sleep/wake, battery transitions and Cmd+Q.
- Test Russian and English, long text, keyboard layout and accessibility on iPhone.
- Measure command/Stop latency, idle CPU, wakeups and Supabase traffic for the week.

Local status on 2026-09-27: Xcode 27.0 (27A266a), its first-launch components
and iOS 27.0 Simulator runtime are installed. Both simulator and unsigned iPhone
builds succeeded. The app was installed and launched in a dedicated simulator;
the Russian and English sign-in screens were visually checked. The macOS app
build succeeded with the full Xcode toolchain, followed by all 179 Swift tests.
The database migration/security checks passed in temporary PostgreSQL 17.11.

Physical-device follow-up: Developer Mode is enabled and a Personal Team signing
identity is available. The signed iPhone build succeeded, its signature passed
`codesign --verify --deep --strict`, and `devicectl` confirmed installation of
`com.contextdesk.mobile` on the paired iPhone. The embedded profile includes that
device and expires on 2026-10-04 at 20:05:25 UTC. First launch was initially denied by iOS
security. The user subsequently trusted the certificate. Physical launch, live Auth login
and one-time setup consumption are now verified. Supabase REST checks passed for
owner isolation, anonymous denial, selected projects, duplicates, single claiming,
immutable commands, no uncertain replay and cascade cleanup. The test used only
synthetic data; no agent task was dispatched. The Mac app still needs the user to
reopen it, select projects and enable access for an actual phone-to-agent check.

Installer handoff: a local `mobile-setup.json` with `url`, public `key`, `email`
and `password` can be placed in the dedicated Mac app home or the iPhone app's
Documents directory using development-device installation tools. Opening the Mac mobile-access settings (or launching the iPhone app) validates
and deletes it before using the values; successful login saves only session tokens
in Keychain. Never bundle or commit this file. Constructing the Mac model alone never consumes the handoff, so tests cannot
steal the installer file. The Mac still requires explicit project selection and enabling; the phone restores its own saved login on launch.
The latest Mac build succeeded (37.19 s), followed by 180 passing tests (18.495 s).
The signed iPhone build and installation also succeeded. Live phone-to-agent
execution remains unverified, so the observation week has not started.

## iPhone interface follow-up (2026-09-27)

The native chat list now supports search and message previews. The conversation
uses a scrollable transcript and bottom-pinned composer with per-chat session drafts.
The navigation-bar keyboard button and interactive scrolling dismiss the keyboard; successful
submission dismisses it automatically when the draft was not changed while sending.
A failed submission retains its text. The existing Mac artwork is packaged as the
iOS app icon. Connection age, approvals and the latest command state remain visible.
The simulator-only `-mobile-preview` and `-preview-chat` launch arguments use
synthetic content without cloud access for visual checks.

### Project chat disclosure (2026-09-30)

Each project initially shows five chats in the host's existing order (pending
approvals first, then most recently updated). Show more adds five rows at a time;
Show fewer returns to five. Disclosure is independent for each project/device
and stays in place during live snapshot updates and navigation. Search covers
all synchronized chats, including hidden rows, without changing disclosure state.
The section shows its chat count and warns when hidden chats need an approval.
Labels are available in Russian and English.

Navigation uses chat identifiers to open the current model on demand. Row equality
compares only displayed title, preview and activity/approval status, so unrelated
snapshot changes do not require rebuilding unchanged row bodies. This is a UI
change, not network pagination: the existing cap remains 20 chats total per Mac,
with one shared Realtime connection. Hidden chats continue to synchronize; a
100-chat mobile feed and bandwidth/CPU improvements have not been measured or
implemented. Simulator-only `-preview-project-list` supplies two larger project
lists and an empty project for disclosure/search checks without cloud access.

Native push notification setup and its remaining live checks are described below.

Scroll regression verification: the bounded transcript uses eager layout and a
bottom default anchor; the jump button is governed by measured viewport position.
The `ContextMobileUITests` target verifies a long chat opens at its last message,
three scroll-away/jump-back cycles and keyboard dismissal. Run with:

```sh
xcodebuild -project Mobile/ContextMobile.xcodeproj -scheme ContextMobile \
  -destination 'platform=iOS Simulator,name=Context Desk Verification' \
  -derivedDataPath .build/mobile-ui-tests CODE_SIGNING_ALLOWED=NO test
```

## WebSocket delivery follow-up (2026-09-28)

The polling loops were removed from `MobileModel` and `MobileRemoteHost`.
`RemoteRealtime` owns subscription readiness, heartbeat, network changes,
reconnection and private Presence. `RemoteEventWork` serializes/coalesces event
work without a timer when clean. Authentication refresh is shared by REST and
WebSocket clients; uncertain refresh and command outcomes are never replayed.
The original database migration remains unchanged; the next migrations add
atomic compact signals, private-channel authorization and revisioned chat patches. A database sequence prevents revision reuse when a
cloud copy is deleted and recreated with the same Mac ID.
It was applied to the existing app-owned Supabase project and read back as v2.

The standalone live harness uses only app-owned setup credentials and synthetic
random device IDs; no agent task is dispatched. It does not print credentials or
save Auth sessions. Build/run explicitly (it accesses the configured live project):

```sh
xcrun swiftc -swift-version 6 -parse-as-library \
  Sources/ContextCore/Localization.swift Sources/ContextCore/MobileRemote.swift \
  Sources/ContextCore/MobileRealtime.swift scripts/verify-mobile-realtime.swift \
  -o .build/verify-mobile-realtime
.build/verify-mobile-realtime
```

Observed in the native live harness: snapshot notification 106 ms and command
notification 97 ms, measured from before the REST write through commit and receipt.
Over 26 seconds idle, two connections made zero REST data requests and exchanged
194 sent + 682 received WebSocket payload bytes. This excludes TLS/TCP overhead,
measures one short sample, and does not establish battery use or sustained p95
latency. Private-topic rejection, anonymous denial, changed-chat reads, no-op
suppression, disconnect/reconnect catch-up, deletion, Presence departure, heartbeat,
single command claiming and fixture cleanup passed. No actual engine ran.

The simulator UI suite passed in Russian and English, retaining the transcript
and composer while offline; existing scroll/keyboard regressions also passed.
Final build/test/install results are recorded in the local `docs/improvements.md`.

## Photos and keyboard overlap (2026-09-28)

The floating keyboard Done accessory was removed because it overlapped the composer
on iPhone. The navigation-bar keyboard button remains available while typing.
The photo picker accepts up to four images. It downsamples to a maximum 2048-pixel
edge and re-encodes JPEG without source metadata, capped at 512 KiB per photo.
Previews can be removed before submission; photo-only messages are supported.
Photo drafts are held per chat in memory and retained on submission failure.

Apply the additive photos migration and restart the updated Mac app before using
photos. A per-chat capability flag prevents selection against an older Mac snapshot.
Photos are sent atomically in the immutable owner-scoped command, not public URLs.
The existing command RLS, single-claim rules and uncertain-delivery receipt apply.
The Keychain receipt contains identity/text only; status queries omit photo bytes.
Cloud photo payloads expire one hour after a submitted, rejected or uncertain receipt.
A server-side Cron job clears expired payloads every five minutes; pending and
claimed commands retain their photos for delivery/recovery. Text/status rows remain. The receiving Mac
validates JPEG decoding, dimensions and size, writes generated filenames under its
own `mobile-photos/<command UUID>` directory, and supplies these paths in the agent's
prompt for image-tool processing. Local images are temporary: the Mac sweeps every five minutes while the app is
running, with a one-hour grace period after the owning chat becomes idle. Active
chats and approval waits protect their files; old folders without chat metadata
are protected while any chat is active. Grace-period metadata survives restarts.
Expired images cannot be reopened from old transcript paths; attach them again
when needed. Only app-owned UUID/JPEG folders are removed; unknown files, corrupt
metadata and symbolic links are skipped. Cleanup is independent of mobile access;
existing project permissions still apply to agent file access. No engine credentials
or source photo filenames are transferred. This is file-based image-tool input,
not a native multimodal input block. Shared messages can include a bounded JPEG preview. The Mac retains that preview with the chat after transfer cleanup. Recent iPhone-created chats are also listed in the web client.


### Photo retention maintenance

Scope: temporary phone images only. The two deterministic jobs use no model calls.
Cloud input is indexed terminal command expiry; Mac input is image-folder metadata
and current active chats. Neither job retries commands or alters chat history.
Run the retention migration before the named Cron activation migration; the latter
upserts `context-desk-photo-cleanup` on `*/5 * * * *`. Cloud cleanup processes at
most 500 command rows per run and is idempotent. Previously terminal photos get
a fresh hour on migration. Cloud backups, if enabled, follow provider retention.

Verify activation and recent execution (metadata only):

```sql
select jobname, schedule, active from cron.job
where jobname = 'context-desk-photo-cleanup';
select status, return_message, start_time, end_time from cron.job_run_details
where jobid = (select jobid from cron.job where jobname = 'context-desk-photo-cleanup')
order by start_time desc limit 5;
select count(*) as overdue from public.remote_commands
where photos is not null and photos_expire_at <= now()
  and status in ('submitted','rejected','uncertain');
```

To pause only this job, use `cron.alter_job(jobid, active := false)` with the ID
selected above. Do not remove the Cron extension or touch other jobs. If activation
fails, report cloud cleanup as inactive until verified; local cleanup is independent.
For local errors, inspect the app's localized error and folder permissions. No
measured storage savings are claimed until real expiry runs occur.

## Project files and answer clipping (2026-10-18)

Tap a project file path in an answer (a path chip or a file link) to open the file.
The phone queues a read-only `file` command; the Mac reads the file itself, without
the agent, and answers once into the owner-only `remote_files` table. The phone reads
and deletes the answer; scheduled cleanup removes leftovers after 10 minutes.
Only regular files inside the chat's project folder are returned (symbolic links are
resolved first); secrets such as `.env*`, keys and `.git/` stay on the Mac.
Markdown is rendered, other text is shown as is (first 256 KiB), and PDF pages and
images arrive as JPEG (up to 12 pages). Older Macs or schemas without the table keep
copying the path. Apply `202610180001_remote_files.sql` and
`202610180002_remote_files_cleanup_cron.sql`, then restart the Mac app.

The snapshot keeps 2,000 characters per message; the cut ends at the
last whole Markdown block and never inside a code block or table. Agents in every
chat are asked to put the conclusion first and keep answers near 1,800 characters.
The simulator-only `-preview-file <path>` argument opens the viewer with synthetic
content for visual checks.

## Full messages on the phone (2026-12-01)

The Mac writes the full text of every listed chat to `remote_web_messages`, the table of the web
client: web chats keep their latest 500 messages, the phone's other chats their latest 60
(`WebChats.phoneMessageLimit`), each up to 100,000 characters. No migration beyond
`202611060001_remote_web.sql`. `RemoteChat.webMessages` is set when the cloud holds the rows.
A chat that leaves the phone's list leaves the table; a row set the cloud refuses (4xx) is skipped
for that subscription, the chat keeps its clipped text and the snapshot is still published.

The phone reads the rows when a chat opens (`MobileModel.openFull`) and follows the `web` change
event of the open chat only, at most one read per 1.5 seconds: rows changed since the latest
`updated` it has seen, plus the ID list, which shows messages that left the window.
`RemoteChat.transcript(full:)` merges them into the snapshot: a complete, longer snapshot text
wins (streaming runs ahead of the table). The chat shows its latest 20 messages; "Show earlier
messages" adds 20 at a time. Older Macs publish no `webMessages`, so the phone keeps the clipped text.

Approvals (same date): `RemoteApproval.canAllowTurn` and `canAllowChat` publish the wider scopes
of the desktop card; the phone answers with `allow` and `RemoteCommand.allowTurnDecision` or
`allowChatDecision` in the text column (no migration). Empty text still allows once; an unknown
or unpublished scope is rejected. A request is approvable up to `RemoteApproval.detailsLimit`
(32,000 characters; 8,000 before).

Since the same date the role picker lists every role the desktop composer offers, also above the
project's role (user decision, `PERMISSIONS.md` section 4). Add-ons stay within the project default.

## Days away from the Mac (2026-12-01)

The phone works from any network; the Mac must stay logged in, awake and online.

- Power and lid: leave the Mac on its charger with the lid open. On external power the app prevents
  idle sleep; a closed lid without an external display still puts the Mac to sleep.
- Keep-alive: `zsh scripts/install-keepalive.sh` (run it in Terminal yourself; it uses `launchctl`)
  installs the launchd job `local.daniil.switchboard.keepalive`. Every 3 minutes it opens
  `build/Switchboard.app` when its process is gone: after a crash, or after a self-restart whose
  helper gave up (it waits 120 seconds for the old process). Remote access then returns by itself
  (`autoEnable`). The log `~/Library/Logs/Switchboard/keepalive.log` gets a line only when the job
  opens the app. While the job is installed, Cmd+Q is undone within 3 minutes;
  `zsh scripts/install-keepalive.sh --uninstall` removes it.
- Not covered: a reboot with FileVault (the Mac waits at the password screen), a macOS dialog that
  needs a click (Keychain consent after an app update, privacy prompts), an expired iPhone
  provisioning profile. Avoid loading a new app build while away: the bundle is signed with the team
  identity, so Keychain consent normally survives an update, but a new build that fails to start
  cannot be fixed from the phone.

## Interface refresh (2026-11-05)

The UI is split into one file per screen: `ContextMobileApp.swift` (app and language
root), `MobileModel.swift`, `MobileChatList.swift`, `MobileChatView.swift` (transcript),
`MobileChatDock.swift` (everything pinned under the transcript), `MobileComposer.swift`,
`MobileSettings.swift` (settings, chat settings, new chat), `MobileStatus.swift` (connection
line, delivery notice, shared wording) and `MobilePreview.swift` (simulator fixtures).

- Chat list: one connection line per Mac at the top; then "Needs you" (approvals and
  unconfirmed sends, across every Mac and project) and "Working" (running chats); then the
  projects, which still list every chat. Search shows matches in their projects only. Rows
  show the agent when the snapshot reveals it (Codex chats carry settings with a model;
  read-only records are Claude scheduled runs; other chats show none) and the running
  turn's elapsed time. The snapshot has no per-chat or per-message time, so rows and
  messages show no update time; adding one would be a protocol change.
- Chat: the pending approval is pinned above the composer (one card, "1 of N" when more
  wait; the first without an accepted reply is shown), replacing the "Awaiting approval"
  shortcut. While the agent works, a one-line activity with elapsed time sits there instead.
  Decline and Allow share a row while both labels fit on one line and stack otherwise
  (`MobileApprovalButtonsLayout`), so neither label is shrunk or cut at large text sizes.
- Delivery receipts are per chat (`RemoteReceipts`, Keychain account `pending-commands`; the
  single `pending-command` receipt of earlier builds is migrated on sign-in). An unconfirmed
  command blocks later sends, Stop, approval replies and settings in that chat only and is
  never resent automatically. Its notice offers Check delivery; once the cloud proves the
  command absent, Send again (same command ID) or Discard. After a relaunch the phone holds only
  the receipt (identity and text, never photos), so it offers Discard and asks to write the message again. New chats are keyed by project:
  an unconfirmed creation blocks another creation in the same project and is listed under
  "Needs you" until the Mac publishes it. File reads still skip receipts.
- The language switch applies at once (`L10n.use`); the Mac still keeps one language per launch.
- Simulator fixtures: `-preview-groups` adds running, approval and read-only chats in a second
  project; `-preview-unconfirmed` adds an unconfirmed send and an undelivered new chat.

## Questions, working chats and add-ons (2026-11-05)

Apply `202611050001_remote_interactions.sql` after the file migrations, then restart
the Mac app. It adds the command kinds `answer`, `queue` and `interrupt`, an immutable
`answers` column, role and add-on keys in chat settings, and `remote_interactions_version()`
(returns 1). Before it, the database rejected every settings command that carried a
`role`, which the Mac publishes for every chat with an explicit role. The phone calls
`RemoteAPI.preflight(command)` (photos, settings and interactions schema checks) before
saving a delivery receipt; older Macs reject the new kinds as unknown commands.

- **Questions and forms.** `RemoteChat.interactions` lists up to 4 pending questions or
  tool forms per chat (approvals stay in `approvals`), with header, question, options
  (label, description, preview) and whether free text is accepted. The phone answers with
  `RemoteCommand.answer` and the exact request handle; the Mac rejects unknown, answered
  or changed requests and answers the desktop would not accept. Forms, links and
  unsupported forms can be declined (`RemoteCommand.decline`, kind `deny`), as on the
  desktop. Requests with a secret field, link requests and requests that exceed the phone
  limits (8 questions, 12 options, text limits, 16,000 characters in total) are published
  read-only with `canAnswer = false` and a `macOnly` reason; a shortened form is never
  answerable. Answers are command data in the owner-scoped queue, like message text.
  Claude multi-select questions are still declined by the Mac before any UI sees them.
- **Working chats.** `queue` puts the message in the chat's desktop queue: it runs after
  the current turn in queue order and waits in a paused queue exactly like a message typed
  on the Mac. `interrupt` is the desktop "Interrupt and send": it carries the observed turn
  ID, is rejected for any other turn, stops that turn and sends the message next with the
  interruption note. The Mac saves the queued message before it reports `submitted`; if
  that write fails, the message is taken out again and the command is `rejected`. Both
  are claimed behind any claimed or uncertain message of the chat; an interrupt whose stop
  request fails is reported uncertain and its message stays in the paused queue, never
  sent on its own. `RemoteChat.queue` shows up to 10 queued messages
  (500 characters each) with the phone command that queued them; `canQueue` and
  `canInterrupt` advertise the actions per chat and are withdrawn while the cloud schema
  lacks them. Queued photo folders stay protected until their chat's queue is empty.
- **Roles and add-ons.** Chat and project settings publish the selectable add-ons
  (`addOns`) and the project's default (`projectAddOns`); a chat's `options.addOns` holds
  the add-ons it runs with. A phone may turn on only add-ons the project's default role and
  add-ons already grant (an Operator project grants both), and may always turn off the ones
  that are on. Roles: any role the Mac lists (since 2026-12-01 all composer roles). `configure` without `addOns` leaves them unchanged, so older phones keep
  working; with `addOns` the expected settings must carry them too.
  `RemoteCommand.configure` sends add-ons only when they change and the host lists
  `settings.addOns`, so a model-only change needs no interactions schema.

### Phone interface (2026-11-05)

- **Question card** (`MobileQuestionCard` in `MobileChatDock.swift`): after a pending approval,
  the first question or form without an accepted reply is pinned above the composer ("1 of N").
  Options are rows with label and description (the chosen option's preview shows under them);
  "Other answer" is a free-text row where the agent accepts one and replaces the option. Send
  is enabled only while `RemoteInteraction.validate(answers:)` passes; Decline appears when
  `canDecline`. Mac-only requests show their `macOnlyMessage` and the question text, no form.
  The questions scroll inside a box capped at about a third of the screen above the keyboard,
  so the composer stays visible. The reply's status shows on the card once every request has a
  reply. Questions count under "Needs you" and in the row status like approvals.
- **Working chat** (`MobileComposerAction`): with an empty draft the button is Stop; with a draft
  it is Queue when `canQueue`, and a long press offers Interrupt and send (when `canInterrupt`)
  and Stop. Without `canQueue` but with `canInterrupt` the button opens that menu. The draft
  clears once the command is stored. `MobileQueueList` shows the chat's desktop queue (three
  rows, "+N more" from `queueCount`, "Queue paused on the Mac"), plus this phone's queue and
  interrupt commands the Mac has not listed yet with their status.
- **Role and add-ons** (`MobileRoleSection` in `MobileSettings.swift`, chat settings and new chat):
  hosts that publish roles get a role picker ("Project default: …") instead of the access
  picker. Add-on toggles follow `RemoteChatSettings.addOnChoices` (ContextCore): on only within
  the project default (the project's published `addOns`) or while the Mac already has it on, off
  always; an add-on on beyond the default says that only the Mac can turn it on again. The
  composer chip shows the role name and one symbol per add-on that is on (envelope, globe).
- Simulator fixtures: `-preview-question`, `-preview-form-maconly`, `-preview-queue`
  (`-preview-queue-paused`), `-preview-roles`; `-preview-chat-settings` and `-preview-new-chat`
  open those sheets for screenshots. `MobilePreviewTransport` answers both schema RPCs with 1
  and acknowledges command inserts. UI tests: `Mobile/UITests/InteractionTests.swift`.


### Project access requests without push notifications

Settings proposals with a known source chat appear in that chat's pending approval dock.
The existing remote snapshot stores them in the database; the existing durable command queue
carries Apply settings / Decline back to the Mac. All target projects must be explicitly shared.
The card states that the grant persists for the project and lists the effective settings diff.
No APNs, extra server sender, database migration or background iOS execution is required.

Mac-owned single-use handles bind the decision to the current reviewed proposal and target
project settings. Changed/deleted files, local decisions, hidden projects and host restarts
invalidate old answers. Truncated or partially skipped requests cannot be approved remotely.
Updated iPhone clients send an explicit persistent-settings marker in the existing command
text column; old Allow once clients cannot apply project settings. The Mac can apply a request
while the provider is disconnected and acknowledges only after saving settings. A failed save
is uncertain. New permissions apply at the next agent launch. The Mac queues the same fixed
continuation as a desktop decision; it never sends proposal-supplied text or replays an uncertain turn. This path is shared by Codex and Claude.


### Existing-profile signing without Xcode account access

`python3 scripts/install-mobile-manual.py --launch` uses an existing development profile
for this app and iPhone. It builds unsigned under the caller's current permissions, disables
only the compiler's nested macro sandbox, signs through the named `codesign` command,
verifies the seal and installs once. It never exports keys, renews a profile or retries
installation automatically. `--source PATH` selects an explicit verified source snapshot.
Developer clean build and signature verification passed with the existing `swift` and
`apple-signing` sets. Use `--sign-only`, then the app-owned tool below. Direct CLI installation
remains blocked by CoreDevice artifact access (Info.plist, EPERM); no automatic fallback is attempted. A fresh profile still requires account-side provisioning. Logs are stored in
`.build/mobile-manual-signing/`.


### Developer installation through Switchboard

Under the external boundary, use `python3 scripts/install-mobile-manual.py --sign-only`
(or `--source PATH --sign-only` for a verified snapshot), then call `install_mobile_app`.
The app-owned tool accepts no paths, commands or device identifiers. It verifies and installs
the newest signed `.app` under `.build/*/Build/Products/Debug-iphoneos/` (for this app
`.build/mobile-device/...`) on the configured iPhone. The source script refuses direct
device installation inside the boundary. Existing apple-signing access is required;
Reader/Editor do not receive this tool. Since 2026-11-14 other signing projects get it too;
an app ID stays with the first project that installed it. Tool installation receipts live
in app-owned Switchboard-sandbox/mobile-installs and prevent redispatch after uncertain outcomes.
Profile renewal remains a separate account-side operation. No extra signing credentials are copied.


Developer build, signature, host-tool installation and launch were verified on 2026-11-13.
The tool currently waits 15 seconds for installation. A timeout records an uncertain result;
it must not trigger another install. Reconcile with a read-only query of the same app:

```sh
xcrun devicectl device info apps --device 00008140-0016658A0E13001C --bundle-id com.contextdesk.mobile --include-container-paths
```

Compare the returned bundle container/version with previously recorded state. App presence
alone does not prove a fresh installation; leave the result uncertain if evidence is inconclusive.

## Native iPhone notifications (2026-11-13)

Verified on 2026-11-13: Mac build and 65 selected Swift tests; unsigned simulator and signed device builds; strict signature; device installation and launch; test and real-chat push delivery; post-fix notification tap opens the chat. The database migration tests passed in the user’s Terminal. Automated simulator UI tests remain blocked by the agent sandbox; away hold/release, withdrawal, foreground suppression and language switching have not all been exercised on the device.
Apply `supabase/migrations/202611130001_remote_push.sql` in the Supabase SQL editor
once after the existing migrations. The table holds owner-scoped installation tokens,
not notification text. Both devices must use the same account.

Enable Push Notifications and Time Sensitive Notifications on `com.contextdesk.mobile`.
Refresh the device provisioning profile through Xcode: it must include
`aps-environment = development` and `com.apple.developer.usernotifications.time-sensitive`.
The manual signing script refuses a profile missing source-required entitlements.
The app-owned installer verifies the signature, bundle ID and team; it does not have
an entitlement allow-list that needs changing for push.

In Mac Settings → Advanced → Mobile access → iPhone notifications, import the sandbox
APNs `.p8` key yourself and set its Key ID and Team ID. Agents must not read the key.
The app stores it in its reserved `Switchboard.APNs.v1` Keychain item. Enable notifications
on the Mac and in iPhone Settings inside the app. Allow the iOS system prompt.
Use the Mac test button after signing and installing both apps and applying the migration.

By default the Mac holds notifications until its screen locks or input is idle for
120 seconds. Requests stay held while pending; turn and attention notices wait at most
ten minutes. Default text includes the subject and project, without chat content.
The optional detail setting includes chat text, readable by Apple. Text follows each
phone's language. A tap opens its chat; the open chat suppresses foreground banners.
Answered requests are withdrawn through a background push, or cleaned up after the
next foreground synchronization. Background delivery can be throttled or skipped.

The Mac must remain awake, online and running with mobile access enabled. APNs may
store only one notice per app while the phone is offline. Badge values sent by one
Mac cover that Mac; the phone recomputes the total when it opens. Lock-screen approval
buttons, encrypted notification extensions and production APNs setup are deferred.

Before calling delivery verified, check test delivery on a locked phone, approval
holding/release, tap navigation, withdrawal, foreground suppression and both languages.
Build/signature, installation and actual delivery are separate checks.

## Voice input

Apply supabase/migrations/202612010001_remote_dictation.sql to enable the private owner-scoped voice channel. With mobile access enabled on the Mac, tap the microphone beside the iPhone message field, dictate, then tap Stop. Final phrases are appended to the draft.

## Long messages

Apply `supabase/migrations/202612070001_remote_command_text.sql` once after the existing migrations. It raises the cloud cap on a message from the web client or the phone from 32,000 to 1,000,000 UTF-8 bytes (`RemoteCommand.textBytes`, web `limits.textBytes`), enough for a long meeting transcript and below Codex's 1,048,576-character input cap. Until it is applied, a message over 32,000 bytes is refused by the cloud with a send error; nothing reaches the Mac.

## Restart from the phone

Apply supabase/migrations/202612020001_remote_restart.sql once after the existing migrations. Settings → Mac → Restart Switchboard sends one `restart` command (`RemoteCommand.restart`); its chat column is `app:<command id>` and its project is any project the Mac shares. The Mac queues the same idle-time restart as the menu's "Restart after tasks finish" and finishes the command as `submitted`; a pending restart can be cancelled only on the Mac. The phone keeps no delivery receipt and never resends: an unknown outcome is shown, and the queue status tells whether the Mac received it. Without the migration the phone shows the setup error before sending; an older Mac rejects the command.

## Reasoning effort

Apply `supabase/migrations/202612150001_remote_effort.sql` once after `202611050001_remote_interactions.sql`. It allows the optional `effort` key (`1..64` UTF-8 bytes) inside `remote_commands.settings->'options'` and `settings->'expected'` so the Web client and iPhone app can pick reasoning effort for new chats (`create`) and idle configurable chats (`configure`). Unchanged or default effort values are omitted so older cloud schemas continue to work until the migration is applied.
