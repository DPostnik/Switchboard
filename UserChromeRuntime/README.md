# User Chrome runtime

Python 3.9+ standard library only. This transport never opens TCP, launches Chrome,
imports sessions, reads browser profiles, or forwards caller-supplied CDP commands.
`server.py` is bundled with the app. The app owns setup, authorization and lifecycle.

## Installation contract

The app creates a private `0700` state directory and a random `0600` regular file
`control-token` containing at least 32 random bytes encoded as text. It exports the
extension with its stable public manifest key to an app-support directory and
registers `local.daniil.switchboard.browser` under the current user's Google Chrome
NativeMessagingHosts directory. The manifest's `allowed_origins` contains exactly
`chrome-extension://hbhjeiejjmgpjhmmjifnpkdoeehojkmj/`.

The manifest points to an executable shell launcher with fixed, shell-quoted paths:

```sh
#!/bin/sh
exec /usr/bin/python3 -B '/absolute/app-support/runtime/server.py' native --state-dir '/absolute/private/state' --extension-id hbhjeiejjmgpjhmmjifnpkdoeehojkmj "$@"
```

Use an available verified Python executable. The app must surface missing Python as
a setup error. Chrome adds the extension origin argument; native validates it exactly.
Only the user's explicit Load unpacked installation is supported initially.

Start exactly one coordinator per state directory:

```sh
python3 -B server.py serve --state-dir STATE --extension-id EXTENSION_ID
python3 -B server.py status --state-dir STATE
python3 -B server.py pair --state-dir STATE --control-token-file STATE/control-token --profile-id PROFILE --code 123456
python3 -B server.py set-enabled --state-dir STATE --control-token-file STATE/control-token --enabled true
python3 -B server.py grant --state-dir STATE --control-token-file STATE/control-token --chat-id CHAT --project-root PROJECT
python3 -B server.py revoke --state-dir STATE --control-token-file STATE/control-token --chat-id CHAT
python3 -B server.py select-profile --state-dir STATE --control-token-file STATE/control-token --profile-id PROFILE
python3 -B server.py shutdown-if-idle --state-dir STATE --control-token-file STATE/control-token
```

`grant` optionally accepts `--profile-id`; otherwise it uses the last explicitly
paired profile. Its private stdout JSON contains `capability`, `chatId`, `profileId`,
`projectRoot`, `expiresAt`. The app saves only the capability to a private `0600`
regular file, then starts the per-chat adapter:

```sh
python3 -I server.py mcp --state-dir STATE --chat-id CHAT --profile-id PROFILE --capability-file PRIVATE_FILE [--max-observation-bytes BYTES]
```

Do not put either secret in command arguments or logs. Grant renewal retains an
unexpired token for the same chat/profile/project. Revocation removes it permanently;
issuance after revocation creates a new token. The app must revoke on effective role
permission removal and disable globally with `set-enabled --enabled false`.
The adapter cannot mint grants; its fixed chat/profile/capability applies to every call.

`select-profile` changes the default only to an already paired profile. Existing
grants remain associated with their explicit profile; issuing a replacement grant
for another profile/project revokes the old grant and tab leases first.

`shutdown-if-idle` rejects active leases or in-flight actions with `coordinator_busy`.
It marks shutdown before accepting further actions, acknowledges `shuttingDown:true`,
then exits and removes its socket within 250 ms. Before replacing runtime files,
the installer must receive that acknowledgement and verify socket disappearance.
Never retry a shutdown with an uncertain outcome; inspect status first.

`status` is a bounded metadata snapshot with wire `version`, `runtimeRevision` (9),
`shuttingDown`, `enabled`, `selectedProfileId`,
`profiles` (`id`, `name`, `connected`, `paired`; compatibility `profileId`/`profileName`),
and `leaseCount`. It never includes lease IDs, chat IDs, pairing secrets or capabilities.

`list-leases` and `release-lease --lease-id LEASE` require the app's control token
and are absent from the MCP tool list. The inventory returns each lease's `leaseId`,
`profileId`, `profileName`, `chatId`, `tabId`, optional `title` and the oldest
pending tab `operation` (or null for idle). Release takes away one acquisition's
authority, detaches its debugger and leaves the Chrome tab open. It preserves
the chat grant and other leases. With no acknowledgement, observe the inventory
before taking another action.

## Wire protocol v1

All native/socket frames are four-byte little-endian unsigned length plus UTF-8
JSON object, maximum 900000 bytes. Empty, oversized, truncated and non-object frames
fail closed. Socket permissions are `0600`; parent directory is `0700`; Unix peer UID
must match the current user. A lock prevents a second coordinator from replacing a
live socket. No generic shell or generic debugging endpoint exists.

The extension sends `hello` with `version:1`, persistent `profileId`, `profileName`,
a six-digit `pairingCode`, and, after pairing, persistent `pairingSecret`. The native
helper wraps this as `{type:"native",origin,hello}`. The app pairs by matching the
extension-displayed code. Pairing generates a random per-profile reconnect secret,
stored only in private app state and extension local storage. A paired UUID alone
never authenticates a reconnect. `welcome` contains `version`, `runtimeRevision`, `profileId`, `paired`,
`sessionId`, fresh session `capability`, and (only when authenticated/just paired)
`pairingSecret`. Pairing sends another welcome over the existing connection.
A paired profile that proves its secret replaces its own older connection: the old link
closes, its leases end and its pending requests get an unknown outcome. An unpaired
profile is still refused with `profile_already_connected`. Since runtime revision 9 the
coordinator answers `{type:"ping"}` with `{type:"pong"}`.

Coordinator requests contain `type:"request"`, `version:1`, `id`, `operation`,
`profileId`, `chatId`, `sessionId`, session `capability`, `leaseId`, `params`.
The extension never receives the app's chat grant or control token. Responses are
`{type:"response",id,result}` or `{type:"response",id,error:{code,message}}`.

Operations are status/list/select/open/read/find/screenshot/input/verify/upload/release.
Their arguments are documented in `UserChromeExtension/README.md`. The extension's
`hello` carries a feature `revision` (absent means 1; current 5). The coordinator refuses
arguments newer than the connected extension with `extension_update_required` before
the action journal, so the same action ID works after a reload: revision 2 covers
coordinate input, double/triple/right click, `scroll_to`, `set_value`, type and key
without a ref, key chords, scroll at a ref, input with `frameId`, and `waitSeconds`/`clip`.
Revision 3 supports selecting a chat's existing lease, app-only exact-lease release,
and lease-tagged tab metadata. Revision 4 adds file-chooser interception on upload
buttons/labels and `x,y` upload targets, chunked upload staging (`upload-chunk` frames
up to 15 MiB combined without passing local paths), structured page error codes, and
scanning past 200 controls during `find`. Revision 5 adds text-free `controlsOnly`
scanning up to 800 interactive controls (filtering non-interactive ARIA layout roles),
inline combobox `options` snapshots on `input`, and `input(action="batch", steps=[...])`
for executing 1–15 sequential ref-based steps under one `documentToken`. The MCP `initialize` response includes concise
usage and upload instructions, and MCP `list` gives the caller its own `leaseId`
for recovery, and an `ownerChatId` for a tab held by another chat. Selecting a tab
with no lease still requires explicit user selection.
The MCP adapter returns a screenshot as an image plus a text block with its metadata
(`width`, `height`, `url`, `documentToken`, `viewport`, `zoom`).
Open/select receive an app-issued lease ID and return `tabId`. Explicit existing-tab
selection requires `userSelected:true`. Every other tab operation checks the durable
(profile, tab, chat) lease. Input/upload require the last observation's exact URL and
document token in the extension. The extension exposes fixed bounded commands only.
Upload resolves project-approved paths, walks components with no-follow file handles,
checks regular files and sends bounded bytes, never a local path, to the extension.
Combined upload bytes are at most 512,000 inline or 15 MiB chunked; JPEG screenshots
at most 700,000 base64 bytes.

Stop events `{type:"event",event:"stop",profileId,chatId?,tabId?}` revoke grants/leases.
Host revocation messages include authenticated session/profile, chat and optional tab.
The extension immediately invalidates queued work and detaches only its debugger.
An action already executed cannot be undone. Existing tabs stay open unless an
explicit close targets an agent-created tab.

The SQLite action journal stores only action ID, chat, operation and dispatch state
(`actions (id TEXT PRIMARY KEY, chat TEXT, operation TEXT, state TEXT)`).
Explicit string `actionId` values are idempotently scoped per chat via `scoped_action_id(chat_id, action_id)`
(`act_<32hex>`) in both `mcp()` and `Coordinator.execute()` so different chats never collide on short IDs
like `list-1` while per-chat reuse is still rejected; omitting `actionId` generates a UUID, and non-string
values fail closed with `invalid_params`. On startup, a one-time transactional migration (`PRAGMA user_version`
`0 -> 1` with a `0600` `actions.sqlite.pre-v1.bak` backup, no `DROP TABLE`) inserts `act_...` counterparts for
legacy rows (converting `dispatched` to `unknown`). Dispatch is committed before sending. Disconnect,
timeout or coordinator restart leaves `unknown`, never automatic replay. An operation that arrives
within 40 s after the coordinator starts or the paired profile disconnects waits for the extension
(it retries within seconds, then on a 30 s Chrome alarm) before it is journaled or sent; later it waits only
0.4 s and is refused with `paired_profile_disconnected: <guidance>`, which names the user's next steps and the
last disconnect reason. After an `unknown` outcome on
`input` or `upload`, the coordinator sets `observationRequired` on that tab lease and blocks further
`input`/`upload` mutations with `unknown_outcome_observe_required` (before journaling) until a successful
`read`, `find`, `screenshot`, or `verify` clears the fence (`release` stays allowed). No page bodies, response
payloads or upload bytes are logged.

`mcp` supports `--max-observation-bytes` (default `24000`; `9000` for Antigravity) and client-side shaping
parameters inside `params` for `read` (`mode`: `full`|`controls`|`text`, `maxTextChars`, `textOffset`,
`maxControls`, `controlsOffset`) and `find` (`maxControls`, `controlsOffset`), stripping them before
forwarding to the coordinator and extension revision 4. Compact `read`/`find` responses paginate via
`nextControlsOffset`/`nextTextOffset`, cap oversized control fields (`data:` URLs), compute `textExcerpt` in
Python for `find`, and strictly fit within `--max-observation-bytes` UTF-8; `read` with `mode="full"` and no
shaping parameters is returned unchanged.

## Connection log

`serve` writes one JSON object per line to stderr: `coordinator_started`, `profile_connected` (with the
extension's `lastDisconnectReason`), `profile_disconnected` (`reason`, `droppedLeases`),
`profile_connect_rejected` (`reason`) and `reconnect_wait` (`waitedMs`, `connected`). Reasons are
`operation_timeout_unknown_outcome`, `replaced_by_reconnect`, `coordinator_shutdown`, `native_eof`,
`welcome_failed` and `read_error:<code>`. The app forwards the lines to the unified log, category `browser`.
Lines never contain secrets, URLs or page data. A coordinator that outlives the app that started it stops logging.

## Validation and limits

```sh
python3 -B -m unittest discover -s UserChromeRuntime -p 'test_transport.py'
```

Tests use temporary private state and a fake native connection, never user Chrome.
Real installed-extension, debugger upload, dialogs, cross-origin frame, signed-in
page and Codex discovery verification remain separate acceptance gates. Local tests
do not prove those gates. The Python helper is not a separately compiled signed
native executable; the app packaging signs its containing resources/launcher.

Profile display names can change on the existing native connection: the extension sends
`{type:"event",event:"profileRenamed",profileName:"Name"}` (1-80 characters).
The coordinator updates only this connection's live and saved name. Authentication,
grants and leases do not change. Authenticated reconnect also refreshes the saved name.

## Code-first setup
The app-only control command `resolve-pairing-code --code CODE` requires the private
control token. It returns only {id,name,connected,paired} for one live unpaired
profile matching six ASCII digits. No match or multiple matches fail closed.
It does not pair, select, grant, or expose any secret in its result.
The user then confirms the returned profile; the existing pair command revalidates
its code and connection. Names need not be unique. Already paired profiles use
select-profile without generating a new pairing secret.
