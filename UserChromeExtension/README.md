# Switchboard Chrome extension

This unpacked Manifest V3 extension controls explicitly leased website tabs through
`chrome.debugger`. It connects only to `local.daniil.switchboard.browser` using
Native Messaging. It does not use a debug port, TCP server, cookies permission,
content scripts, arbitrary caller JavaScript, arbitrary CDP methods, or local paths.

Stable unpacked ID: `hbhjeiejjmgpjhmmjifnpkdoeehojkmj`. The manifest's public key fixes
this ID across updates. No private signing key is included or required for unpacked
installation. A store identity is a separate migration and publication decision.

## Installation and pairing

Use Switchboard's Chrome setup to register its bundled native host and export the
extension directory. In regular Chrome, open `chrome://extensions`, enable Developer
mode, then choose **Load unpacked** and the exported directory. Open the extension
popup and enter its six-digit pairing code in Switchboard. Choose the intended Chrome by the name shown in the extension, then click
Connect this Chrome. If names match, give the intended Chrome a distinct name
in the extension and refresh the connection list. No browser restart or remote debugging setting
is required. Chrome owns its visible debugger indicator.

Each Chrome profile creates its own persistent random UUID in `storage.local`.
The app owns durable pairing; reconnects must prove possession of a locally stored
per-profile pairing secret. The secret never appears in popup state. A new native
connection must receive a fresh session
capability. The extension rejects incognito and non-HTTP(S) tabs.

## Version 1 wire contract

Native Messaging frames contain one JSON object. The fixed native host and
coordinator authenticate the local app and Chrome origin; a paired connection then
issues an opaque capability. Never log capabilities or page bodies.

Extension hello:

```json
{"type":"hello","version":1,"profileId":"uuid","profileName":"Chrome","pairingCode":"123456","pairingSecret":"only-after-pairing"}
```

Coordinator welcome (also sent on pairing confirmation):

```json
{"type":"welcome","version":1,"profileId":"uuid","paired":true,"sessionId":"opaque-id","capability":"opaque-token","pairingSecret":"new-profile-proof"}
```

The pairing welcome supplies `pairingSecret`, stored in extension-local storage and
presented only to the native host on reconnect. A profile UUID alone is insufficient.
After a lost connection, `hello` also carries `lastDisconnectReason`, a short code:
`operation_timeout_unknown_outcome`, `native_disconnected`, `heartbeat_timeout` or
`connect_error`. It is the first failure since the last welcome.

Keepalive: every 30 seconds the extension sends `{"type":"ping"}` and expects
`{"type":"pong"}` within 5 seconds, only when welcome reported `runtimeRevision` 9 or
later. Without a pong it drops the port and its leases, then reconnects.

Request:

```json
{"type":"request","id":"action-uuid","operation":"read","profileId":"uuid","chatId":"chat-uuid","sessionId":"opaque-id","capability":"opaque-token","leaseId":"lease-uuid","params":{}}
```

Every request requires `profileId`, `chatId`, `sessionId`, and `capability`. Open and
select also require an app-issued `leaseId`; tab operations match that lease's chat.
Responses use `{type:"response",id,result}` or
`{type:"response",id,error:{code,message}}`. Errors are machine-readable codes.

Operations and parameters:

- `status`, `list`: no tab lease. List returns only titles, URLs, IDs and leased state;
  it does not read page bodies. Output is bounded to 300 website tabs.
- `open`: `{url,active?:false}`. Creates an inactive tab in a `normal` Chrome window
  (never a PWA or popup window; creates a background `normal` window when none exists)
  and places it in the chat's Switchboard group, closing the new tab if grouping fails.
  Pass `active:true` (revision 6) to open the tab active in its normal window for
  video/WebGL/SPA pages that stall while `document.visibilityState === 'hidden'`.
- `select`: `{tabId,userSelected:true}`. Coordinator must verify the user's explicit
  request. Existing tabs stay in their original groups and remain open.
- `read`, `find`, `verify`: optional `{frameId,query}`; find requires nonempty query;
  read also takes `waitSeconds` (0.1-10, a pause before observing) and optional
  `activate:true` (revision 6, activates an inactive tab in its Chrome window before
  waiting/observing without foregrounding the OS window).
  Returns bounded page text, `visibilityState`, controls with `ref`, `documentToken`, URL, `alerts`
  (`role=alert`, `aria-live=assertive`) and frame IDs. Open shadow roots are walked.
  Controls carry form state: `value` (bounded; selected option labels, chosen file
  names), `checked`, `required`, `invalid`, `error` (`aria-errormessage` or the
  browser validation message) and `description` (`aria-describedby`); links carry
  `href`. Sensitive fields (password, hidden, one-time-code, `cc-*`) never report a
  value. Find ranks controls lexically over name, value, description, link address
  and role words (ru/en) across up to 2,000 walked controls and returns at most
  50 with a `score`; `read` caps controls at 200 and sets `truncated:true` when
  more controls remain.
  Verify is a fresh observation for the caller to compare with its expected result.
- `screenshot`: JPEG of the main-frame viewport, longer side at most 1280 image pixels
  (device pixel ratio included). Response `{mimeType,base64,width,height,url,
  documentToken,viewport:{width,height}}`. The extension keeps the latest full
  screenshot's pixel mapping per tab for input by `x,y`. `clip:{x,y,width,height}` in
  pixels of that screenshot returns a zoomed region (`zoom`) at up to native
  resolution and keeps the mapping. Optional `waitSeconds` and `activate:true` (revision 6)
  as for read.
  Rejects output over 700,000 base64 characters.
By default, reads, screenshots, pointer/key/scroll input, and file uploads execute in the
background without calling `chrome.tabs.update({active: true})` or foregrounding the
Chrome window, using isolated-world DOM actions with a CDP `userGesture` so the user's
active app, window, tab, and cursor are never stolen. On debugger attach, the extension
also enables best-effort CDP focus emulation (`Emulation.setFocusEmulationEnabled`) and
active page lifecycle (`Page.setWebLifecycleState`, re-applied after top-level navigations)
to reduce background throttling without stealing focus. When a site still stalls while
hidden, callers may opt in to `open({active:true})` or `read`/`screenshot({activate:true})`.
Out-of-process cross-origin iframe coordinate clicks still require the tab to already be
active (`active_tab_required`).

- `input`: `{action,expectedURL,documentToken,frameId?,ref?|x,y,...}`. Arguments are
  validated before Chrome is touched.
  - `click`, `double_click`, `triple_click`, `right_click`: exactly one of `ref` and
    `x,y`. `x,y` are pixels of the latest full screenshot of the tab (no `frameId`);
    they are refused (`screenshot_stale`) when the document, URL, viewport size or
    scroll position changed since it. The element under the point is classified
    first, through same-origin frames and open shadow roots: sensitive fields and
    file inputs are refused (`file_input_use_upload`); a point in a frame the
    debugger cannot enter is clicked and reported `classified:false`.
  - `type`: `text` (1-5,000 characters). With `ref` it clicks and focuses the field;
    without it inserts into the focused element, which must be verifiable, editable
    and not sensitive. A rich-text editor (`contenteditable`) gets the events of real
    typing: `beforeinput` with a target range, then `textInput`, and a DOM edit only when
    the editor (Slate, Lexical, ProseMirror, Draft.js) did not handle them. Line breaks go
    in as Shift+Enter, so multi-line text does not submit a chat composer.
  - `key`: a closed list (Enter, Tab, Escape, Backspace, Delete, Space, arrows, Home,
    End, PageUp, PageDown, one printable ASCII character) with modifier chords
    (`cmd+a`, `shift+Tab`, `ctrl+c`), at `ref` or the focused element. A printable key
    without a ref follows the sensitive-field rule of type.
  - `scroll`: `deltaY`/`deltaX` (absolute maximum 5,000), at `ref`, at `x,y` or at the
    viewport centre. `scroll_to`: `ref`, scrolls it into view without a click.
  - `set_value`: `ref` plus `value` (label or value of a native select option) or
    `checked` (checkbox, switch or radio; clicked only when the state differs; a
    radio cannot be unchecked).
  - `dialog`: `accept` and optional `promptText`; requires an observed document and
    a matching JavaScript dialog event, and bypasses blocked page evaluation.
  A ref covered by something unrelated is refused (`element_obscured`). A label of the
  field, or a decoration no bigger than the field in a wrapper without other controls
  (a placeholder, a styled switch), does not count as covering it.
  Input by ref works in frames this tab's debugger can enter (same-process frames,
  `frameId` from read); positions are offset by the frame's box
  (`DOM.getFrameOwner`, `DOM.getBoxModel`). Frames in another process are refused
  with `frame_input_unsupported`.
- `upload`: `{expectedURL,documentToken,ref|x,y,files|uploadId}`. The
  coordinator approves project paths and reads bytes (inline up to 512,000 bytes,
  or chunked via authenticated `upload-chunk` frames up to 15 MiB combined, at
  most 8 paths from MCP / 10 files in the extension). The extension accepts no
  local paths. When `ref` resolves directly to a file input, its `<label>`, or a
  unique nested `<input type="file">`, it sets files via `DataTransfer`. When
  targeting an upload button or `x,y` coordinates of the latest screenshot, it
  intercepts Chrome's file chooser (`Page.setInterceptFileChooserDialog`), clicks
  the target, resolves the opened input's `backendNodeId` (`DOM.resolveNode`) in
  the frame's isolated world, injects the bytes via `DataTransfer`, and always
  disables interception in `finally`. If Chrome opens no chooser but the page
  clicked a file input in the document, it sets the files on that input
  (`method: clicked_input`). `window.showOpenFilePicker()` pickers
  without a `backendNodeId` fail closed (`file_chooser_unsupported`); OS file
  pickers remain outside the contract.
- `release`: `{close?:false}`. Detaches, revokes ownership, and preserves the tab.
  `close:true` is accepted only for tabs this extension created for that lease; while
  closing such a tab, the extension keeps the debugger attached long enough to accept
  a `beforeunload` ("Leave site?") dialog via `Page.handleJavaScriptDialog` so closing
  dirty pages does not hang or disconnect the paired profile. Other dialog types and
  dialogs outside explicit close are never auto-accepted.

Authenticated revocation:

```json
{"type":"revoke","version":1,"profileId":"uuid","sessionId":"opaque-id","capability":"opaque-token","chatId":"chat-uuid","tabId":123,"leaseId":"lease-uuid"}
```

Popup Stop emits `{type:"event",event:"stop",version:1,profileId,chatId?,tabId?,leaseIds}`.
The coordinator must persist revocation and remove matching chat grants. Extension
Stop takes effect locally before notifying the app. Disconnect/detach drops leases;
no mutation is replayed. At most 1,000 recent mutation IDs are retained locally;
coordinator's durable action journal remains authoritative after local eviction.

## Boundaries and validation

Only fixed, packaged functions execute in a debugger-created isolated world.
Documents receive random tokens; refs resolve through WeakRefs in that world.
Mutation requires an exact observed URL and document token. Password, hidden,
one-time-code, and recognized payment inputs cannot be targeted by ref.
Screenshots can still contain user-visible sensitive information.

Stop cancels queued work and checks revocation before each debugger command. A
command Chrome already accepted may finish; Stop cannot undo a website submission.
Service-worker recovery reconnects transport only. Old requests are never retried.
Reconnection is automatic: retries after 1, 2, 5 and 10 seconds, then a 30-second
`reconnect` alarm until the next welcome. Chrome startup, window focus and tab
activity also start an attempt. After `operation_timeout_unknown_outcome` the extension
stays disconnected until the hung Chrome call settles, then reconnects with new authority;
the old session, leases and request are not restored.
User-owned tabs are never moved, closed, or restored from disk.

Cross-origin frames can be selected for reads when Chrome exposes their debugger
execution context. Out-of-process frames would need `Target.setAutoAttach` child
sessions (Chrome 125+); they are not attached, so input there needs coordinates.
Out-of-process frame coverage, JS dialogs, File/DataTransfer upload acceptance,
and real signed-in session behavior require the manual fixture acceptance gate;
mock tests do not establish browser compatibility. Closed shadow DOM, native
browser dialogs, CAPTCHA, passkeys, and browser-privileged pages are unsupported.

Run authority and lifecycle checks with `node --test UserChromeExtension/controller.test.js`.
No npm install or generated assets are needed. Production export includes runtime
files only: manifest, worker, controller, page, popup files, and both locale folders.
