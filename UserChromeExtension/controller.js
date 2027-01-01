import {observePage, pageInfo, resolveElement, resolveFileInput, watchFileInput, inspectPoint, inspectFocus, selectOption, domClick, domType, domKey, domScroll, isObscured, editContent, setFieldValue, insertFieldText, readComboboxOptions, stageUploadChunk, installUpload, installUploadNode, renderTabOverlay} from './page.js';

export const HOST = 'local.daniil.switchboard.browser';
export const VERSION = 1;
// Feature revision of the extension's operations within wire version 1. The coordinator rejects
// arguments newer than the connected extension with a reload hint instead of a vague failure.
export const REVISION = 6;
const INPUT_ACTIONS = new Set(['click', 'double_click', 'triple_click', 'right_click', 'type', 'key', 'scroll', 'scroll_to', 'set_value', 'dialog', 'batch']);
const BATCH_STEP_ACTIONS = new Set(['click', 'type', 'key', 'set_value']);
const POINTER = {click: ['left', 1], double_click: ['left', 2], triple_click: ['left', 3], right_click: ['right', 1]};
const MAX_IMAGE_SIDE = 1280;
const MUTATIONS = new Set(['open', 'select', 'input', 'upload', 'release']);
const OPERATIONS = new Set(['status', 'list', 'open', 'select', 'read', 'find', 'screenshot', 'input', 'verify', 'upload', 'release']);
const MAX_FRAME = 900000;
const MAX_INLINE_UPLOAD_BYTES = 512 * 1024;
const MAX_STAGED_UPLOAD_BYTES = 15 * 1024 * 1024;
const MAX_UPLOAD_FILES = 10;
const MAX_UPLOAD_CHUNKS_PER_FILE = 100;
// Fast retries while the worker is alive. The repeating alarm continues after them and after a worker restart.
const RECONNECT_DELAYS_MS = [1000, 2000, 5000, 10000];
const RECONNECT_ALARM = {delayInMinutes: 0.5, periodInMinutes: 0.5};
const PAGE_ERRORS = new Set([
  'stale_document', 'stale_ref', 'sensitive_input', 'file_input_use_upload',
  'element_unavailable', 'element_obscured', 'ref_is_not_select', 'option_not_found',
  'option_disabled', 'file_input_required', 'single_file_required', 'upload_stage_missing',
  'no_focused_element', 'focused_element_unverified', 'focused_element_not_editable', 'cross_origin_frame'
]);
// Page functions are serialized one by one; these are the helpers they share.
const PAGE_HELPERS = [isObscured, editContent, setFieldValue, insertFieldText].map(String).join('\n');
const pageCall = (fn, args) => `(() => {${PAGE_HELPERS}\nreturn (${fn.toString()})(${JSON.stringify(args)});})()`;
const fail = (code, message = code) => Object.assign(new Error(message), {code});
const identifier = value => typeof value === 'string' && /^[a-zA-Z0-9_-]{1,160}$/.test(value);
// Chats started on the Web have the ID `web:<UUID>`.
const chatIdentifier = value => typeof value === 'string' && /^[a-zA-Z0-9_:-]{1,160}$/.test(value);
const validFileName = name => typeof name === 'string' && name.length > 0 && name.length <= 255 && !/[\/\\\x00]/.test(name);
const validBase64 = value => typeof value === 'string' && value.length <= 700000 &&
  /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(value);
const base64Bytes = value => value.length ? value.length / 4 * 3 - (value.endsWith('==') ? 2 : value.endsWith('=') ? 1 : 0) : 0;
function pageError(exceptionDetails) {
  const raw = String(exceptionDetails?.exception?.description || exceptionDetails?.text || '').slice(0, 500);
  const firstLine = raw.split('\n', 1)[0].replace(/^(?:Uncaught\s+)?Error:\s*/, '').trim();
  const code = firstLine.split(':', 1)[0].trim();
  if (PAGE_ERRORS.has(code)) return fail(code, firstLine);
  return fail('page_operation_failed', raw || 'page_operation_failed');
}
const validVersion = value => typeof value === 'string' && /^\d+(?:\.\d+){1,3}$/.test(value);
function compareVersions(a, b) {
  if (!validVersion(a) || !validVersion(b)) return 0;
  const pa = a.split('.').map(Number), pb = b.split('.').map(Number);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const diff = (pa[i] || 0) - (pb[i] || 0);
    if (diff) return diff;
  }
  return 0;
}
export const websiteURL = value => { try { return ['http:', 'https:'].includes(new URL(value).protocol); } catch { return false; } };

export class Controller {
  constructor(chrome, {operationTimeoutMs = 30000, fileChooserTimeoutMs = 3000, heartbeatTimeoutMs = 5000, handshakeTimeoutMs = 10000, reconnectDelaysMs = RECONNECT_DELAYS_MS} = {}) {
    this.chrome = chrome;
    this.session = null;
    this.leases = new Map();
    this.attached = new Set();
    this.attaching = new Map();
    this.detaching = new Map();
    this.groups = new Map();
    this.documents = new Map();
    this.dialogs = new Map();
    this.closingTabs = new Set();
    this.dialogWaiters = new Map();
    this.fileChooserWaiters = new Map();
    // Per tab: pixel mapping of the latest full screenshot, for input by x,y.
    this.shots = new Map();
    // Global epoch: reconnection, a full stop or an expired operation invalidates everything in flight.
    this.generation = 0;
    // Per-chat epochs: revoking one chat cancels only that chat's in-flight work. A single tab's
    // revocation needs no epoch; removing its lease already fails every operation on that tab.
    this.chatEpochs = new Map();
    this.queue = Promise.resolve();
    this.pending = 0;
    this.journal = {};
    this.stopped = new Set();
    this.error = null;
    this.operationTimeoutMs = operationTimeoutMs;
    this.fileChooserTimeoutMs = fileChooserTimeoutMs;
    this.heartbeatTimeoutMs = heartbeatTimeoutMs;
    this.handshakeTimeoutMs = handshakeTimeoutMs;
    this.reconnectDelaysMs = reconnectDelaysMs;
    this.reconnectAttempt = 0;
    this.reconnectTimer = null;
    this.pongTimer = null;
    this.handshakeTimer = null;
    this.welcomed = false;
    // Safe code of the first failure since the last welcome; later failed attempts do not replace it.
    this.lastDisconnectReason = null;
    this.quarantined = false;
    // Settled when the current port is welcomed or dropped.
    this.handshake = Promise.resolve();
    this.settleHandshake = () => {};
  }
  async initialize() {
    const stored = await this.chrome.storage.local.get(['profileId', 'profileName', 'pairingSecret', 'journal']);
    this.profileId = stored.profileId || crypto.randomUUID();
    this.profileName = stored.profileName || 'Chrome';
    this.pairingSecret = stored.pairingSecret || null;
    // Codes never persist. A restarted worker requires a fresh code for an unpaired profile.
    this.pairingCode = String(crypto.getRandomValues(new Uint32Array(1))[0] % 1000000).padStart(6, '0');
    this.journal = stored.journal || {};
    await this.chrome.storage.local.set({profileId: this.profileId, profileName: this.profileName});
  }
  hello() {
    const extensionVersion = this.chrome.runtime.getManifest?.()?.version;
    return {type: 'hello', version: VERSION, revision: REVISION, profileId: this.profileId, profileName: this.profileName, pairingCode: this.pairingCode,
      ...(validVersion(extensionVersion) ? {extensionVersion} : {}),
      ...(this.pairingSecret ? {pairingSecret: this.pairingSecret} : {}),
      ...(this.lastDisconnectReason ? {lastDisconnectReason: this.lastDisconnectReason} : {})};
  }
  async maybeAutoReload(targetVersion) {
    const currentVersion = this.chrome.runtime.getManifest?.()?.version;
    if (!validVersion(targetVersion) || !validVersion(currentVersion)) return false;
    if (compareVersions(targetVersion, currentVersion) <= 0) return false;
    if (this.leases.size > 0 || this.pending > 0 || typeof this.chrome.runtime.reload !== 'function') return false;
    const stored = await this.chrome.storage.local.get(['lastAutoReloadedVersion']);
    if (stored.lastAutoReloadedVersion === targetVersion) return false;
    await this.chrome.storage.local.set({lastAutoReloadedVersion: targetVersion});
    if (this.leases.size > 0 || this.pending > 0) return false;
    this.chrome.runtime.reload();
    return true;
  }
  async welcome(message) {
    if (this.quarantined) throw fail('previous_operation_still_pending');
    if (message.version !== VERSION || message.profileId !== this.profileId) throw fail('protocol_mismatch');
    await this.revoke(undefined, undefined, false);
    if (message.paired === true && identifier(message.pairingSecret)) {
      this.pairingSecret = message.pairingSecret;
      await this.chrome.storage.local.set({pairingSecret: this.pairingSecret});
    }
    this.session = message.paired === true && identifier(message.sessionId) && identifier(message.capability)
      ? {sessionId: message.sessionId, capability: message.capability, runtimeRevision: message.runtimeRevision || 1} : null;
    this.welcomed = true;
    this.error = null;
    this.lastDisconnectReason = null;
    this.clearHandshakeTimer();
    this.clearReconnect();
    this.settleHandshake();
    await this.maybeAutoReload(message.extensionVersion);
  }
  status() {
    return {profileId: this.profileId, profileName: this.profileName, pairingCode: this.session ? null : this.pairingCode,
      paired: !!this.session, connected: !!this.port, error: this.error,
      leases: [...this.leases.values()].map(({leaseId, chatId, tabId, created, title}) => ({leaseId, chatId, tabId, created, title}))};
  }
  async rename(name) {
    this.profileName = name.trim() || 'Chrome';
    await this.chrome.storage.local.set({profileName: this.profileName});
    // Metadata only: preserve the connection, grants and active tab leases.
    this.send({type: 'event', event: 'profileRenamed', profileName: this.profileName});
    return this.status();
  }
  async connect() {
    if (this.quarantined) { this.error = 'previous_operation_still_pending'; this.scheduleReconnect(); return; }
    if (this.port) return;
    this.error = null;
    this.welcomed = false;
    this.clearHandshakeTimer();
    this.handshake = new Promise(resolve => { this.settleHandshake = resolve; });
    try {
      const port = this.chrome.runtime.connectNative(HOST);
      this.port = port;
      port.onMessage.addListener(message => { if (this.port === port) this.receive(message); });
      port.onDisconnect.addListener(() => {
        const message = this.chrome.runtime.lastError?.message;
        if (this.port === port) this.dropPort('native_disconnected', message);
      });
      this.handshakeTimer = setTimeout(() => {
        if (this.port === port && !this.welcomed) this.dropPort('handshake_timeout');
      }, this.handshakeTimeoutMs);
      this.handshakeTimer.unref?.();
      port.postMessage(this.hello());
    } catch (error) { this.dropPort('connect_error', error.message); }
  }
  // For the popup: reports the outcome of this attempt, not the error of an earlier one.
  async reconnect(timeoutMs = 1500) {
    await this.connect();
    let timer;
    await Promise.race([this.handshake, new Promise(resolve => { timer = setTimeout(resolve, timeoutMs); })]);
    clearTimeout(timer);
    return this.status();
  }
  dropPort(reason, message = reason) {
    const port = this.port;
    this.port = null; this.session = null; this.welcomed = false;
    this.error = message;
    this.lastDisconnectReason ||= reason;
    this.clearHandshakeTimer();
    this.clearPongTimer();
    try { port?.disconnect(); } catch { /* Already disconnected. */ }
    void this.revoke();
    this.scheduleReconnect();
    this.settleHandshake();
  }
  // Reconnection only re-establishes transport. No request or mutation is retried.
  scheduleReconnect() {
    clearTimeout(this.reconnectTimer);
    this.reconnectTimer = null;
    if (this.reconnectAttempt < this.reconnectDelaysMs.length) {
      this.reconnectTimer = setTimeout(() => { void this.connect(); }, this.reconnectDelaysMs[this.reconnectAttempt++]);
      this.reconnectTimer.unref?.();
    }
    void this.chrome.alarms.create('reconnect', RECONNECT_ALARM);
  }
  clearReconnect() {
    clearTimeout(this.reconnectTimer);
    this.reconnectTimer = null;
    this.reconnectAttempt = 0;
    void this.chrome.alarms.clear('reconnect');
  }
  clearPongTimer() {
    clearTimeout(this.pongTimer);
    this.pongTimer = null;
  }
  clearHandshakeTimer() {
    clearTimeout(this.handshakeTimer);
    this.handshakeTimer = null;
  }
  // A port can stay open while nothing answers behind it. Coordinators before revision 9 reject ping.
  async heartbeat() {
    if (!this.port) return this.connect();
    if (!this.welcomed && !this.handshakeTimer) return this.dropPort('handshake_timeout');
    if (this.pongTimer || (this.session?.runtimeRevision || 0) < 9) return;
    this.pongTimer = setTimeout(() => this.dropPort('heartbeat_timeout'), this.heartbeatTimeoutMs);
    this.pongTimer.unref?.();
    try { this.send({type: 'ping'}); } catch { this.dropPort('heartbeat_timeout'); }
  }
  send(message) {
    if (JSON.stringify(message).length > MAX_FRAME) throw fail('message_too_large');
    this.port?.postMessage(message);
  }
  receive(message) {
    if (!message || typeof message !== 'object') return;
    if (message.type === 'welcome') {
      // Queue negotiation with requests, so old queued work cannot see new authority.
      this.generation++;
      const port = this.port;
      // A welcome that waited behind a hung operation may outlive its port.
      this.queue = this.queue.then(() => { if (this.port === port) return this.welcome(message); }).catch(error => { this.clearHandshakeTimer(); this.error = error.code || error.message; this.settleHandshake(); });
    } else if (message.type === 'pong') {
      this.clearPongTimer();
    } else if (message.type === 'request') {
      if (this.pending >= 32 || JSON.stringify(message).length > MAX_FRAME) {
        if (this.authenticated(message) && identifier(message.id)) this.send({type: 'response', id: message.id, error: {code: 'queue_full', message: 'queue_full'}});
        return;
      }
      this.pending++;
      const live = this.liveToken(message);
      this.queue = this.queue.then(async () => {
        let reply;
        try {
          if (!this.isLive(live)) throw fail('revoked');
          reply = {type: 'response', id: message.id, result: await this.boundedDispatch(message, live)};
        } catch (error) {
          reply = {type: 'response', id: message.id, error: {code: error.code || 'operation_failed', message: error.message}};
        }
        this.pending--;
        try { this.send(reply); } catch { /* Lost response remains in journal; never replay. */ }
        if (reply.error?.code === 'operation_timeout_unknown_outcome') {
          // Deliver the explicit failure first, then release the coordinator's pending requests. Reconnection stays
          // impossible until the original Chrome call settles; it cannot be cancelled safely.
          this.dropPort('operation_timeout_unknown_outcome');
        }
      });
    } else if (message.type === 'upload-chunk') {
      if (this.pending >= 32 || JSON.stringify(message).length > MAX_FRAME) {
        if (this.authenticated(message) && identifier(message.id)) this.send({type: 'response', id: message.id, error: {code: 'queue_full', message: 'queue_full'}});
        return;
      }
      this.pending++;
      const live = this.liveToken(message);
      this.queue = this.queue.then(() => {
        let reply;
        try {
          if (!this.isLive(live)) throw fail('revoked');
          reply = {type: 'response', id: message.id, result: this.stageChunk(message, live)};
        } catch (error) {
          reply = {type: 'response', id: message.id, error: {code: error.code || 'operation_failed', message: error.message}};
        }
        this.pending--;
        try { this.send(reply); } catch { /* Coordinator drops staged upload if transport breaks. */ }
      });
    } else if (message.type === 'release-lease') {
      if (this.authenticated(message) && identifier(message.id)) void this.releaseFromApp(message);
    } else if (message.type === 'revoke' && this.authenticated(message)) {
      if (message.leaseId) {
        const lease = this.leases.get(message.leaseId);
        if (lease && lease.chatId === message.chatId && lease.tabId === message.tabId) void this.dropLease(lease);
      } else {
        void this.revoke(message.chatId, message.tabId);
      }
    }
  }
  authenticated(request) {
    return !!this.session && request.profileId === this.profileId && request.sessionId === this.session.sessionId && request.capability === this.session.capability;
  }
  // The authority an operation started with: the global epoch and its chat's epoch.
  liveToken(request) {
    const chatId = request?.chatId;
    return {generation: this.generation, chatId, epoch: this.chatEpochs.get(chatId) || 0};
  }
  isLive(live) {
    return live.generation === this.generation && (this.chatEpochs.get(live.chatId) || 0) === live.epoch;
  }
  assertLive(live, lease) {
    if (!this.isLive(live) || !this.session || (lease && this.leases.get(lease.leaseId) !== lease)) throw fail('revoked');
  }
  async boundedDispatch(request, live = this.liveToken(request)) {
    if (this.quarantined) throw fail('previous_operation_still_pending');
    let timeout;
    const operation = this.dispatch(request, live);
    try {
      return await Promise.race([operation, new Promise((_, reject) => {
        timeout = setTimeout(() => {
          this.quarantined = true;
          this.generation++;
          this.session = null;
          this.error = 'operation_timeout_unknown_outcome';
          const cleanup = this.revoke(undefined, undefined, false);
          // Cleanup may itself await a Chrome callback. Neither late completion restores session authority.
          void Promise.allSettled([operation, cleanup]).then(() => {
            this.quarantined = false;
            this.reconnectAttempt = 0;
            if (!this.port) this.scheduleReconnect();
          });
          reject(fail('operation_timeout_unknown_outcome'));
        }, this.operationTimeoutMs);
      })]);
    } finally { clearTimeout(timeout); }
  }
  async releaseFromApp(message) {
    const lease = this.leases.get(message.leaseId);
    const reply = {type: 'response', id: message.id};
    if (!lease || lease.chatId !== message.chatId) {
      reply.error = {code: 'tab_lease_required'};
    } else {
      // Remove authority before any await, even when the ordinary request queue is busy.
      await this.dropLease(lease);
      reply.result = {released: true, closed: false};
    }
    if (this.authenticated(message)) {
      try { this.send(reply); } catch { /* The app will report an unknown outcome. */ }
    }
  }
  async releaseFromPopup(leaseId) {
    const lease = this.leases.get(leaseId);
    if (!lease) return this.status();
    const cleanup = this.dropLease(lease);
    this.announceDetached(lease);
    await cleanup;
    return this.status();
  }
  announceDetached({tabId, leaseId}) {
    try { this.send({type: 'event', event: 'detached', profileId: this.profileId, tabId, leaseId}); }
    catch { /* The coordinator discards disconnected leases. */ }
  }
  async dropLease(lease, {keepDebugger = false} = {}) {
    const {leaseId, tabId} = lease;
    this.leases.delete(leaseId);
    this.stopped.add(leaseId);
    this.documents.delete(tabId);
    this.dialogs.delete(tabId);
    this.shots.delete(tabId);
    this.dialogWaiters.get(tabId)?.();
    this.dialogWaiters.delete(tabId);
    this.fileChooserWaiters.get(tabId)?.(null);
    this.fileChooserWaiters.delete(tabId);
    delete lease.stagedUpload;
    const overlay = lease.overlay;
    clearInterval(overlay?.timer);
    if (keepDebugger) return;
    const cleanup = this.attached.delete(tabId)
      ? this.removeOverlay(tabId, overlay).then(() => this.chrome.debugger.detach({tabId}))
      : this.attaching.get(tabId);
    if (cleanup) {
      this.detaching.set(tabId, cleanup);
      try { await cleanup; } catch { /* Already detached or attachment was cancelled. */ }
      this.detaching.delete(tabId);
    }
  }
  async revoke(chatId, tabId, invalidate = true) {
    if (invalidate && !tabId) {
      if (chatId) this.chatEpochs.set(chatId, (this.chatEpochs.get(chatId) || 0) + 1);
      else this.generation++;
    }
    const leases = [...this.leases.values()].filter(lease => (!chatId || lease.chatId === chatId) && (!tabId || lease.tabId === tabId));
    await Promise.all(leases.map(lease => this.dropLease(lease)));
    // Empty groups may remain in Chrome; unrelated and borrowed tabs stay open.
  }
  async stop(chatId, tabId) {
    const leaseIds = [...this.leases.values()].filter(x => (!chatId || x.chatId === chatId) && (!tabId || x.tabId === tabId)).map(x => x.leaseId);
    const cleanup = this.revoke(chatId, tabId);
    this.send({type: 'event', event: 'stop', version: VERSION, profileId: this.profileId, chatId, tabId, leaseIds});
    await cleanup;
    return this.status();
  }
  onDebuggerEvent(source, method, params = {}) {
    const tabId = source.tabId;
    if (!tabId) return;
    if (source.sessionId) return;
    if (method === 'Page.frameNavigated' && !params.frame?.parentId) {
      this.documents.delete(tabId); this.dialogs.delete(tabId); this.shots.delete(tabId);
      this.fileChooserWaiters.get(tabId)?.(null);
      this.fileChooserWaiters.delete(tabId);
      const lease = this.leaseForTab(tabId);
      if (lease) {
        delete lease.stagedUpload;
        if (this.attached.has(tabId)) {
          // Full navigations can reset Chrome's page lifecycle state on background tabs.
          void this.chrome.debugger.sendCommand({tabId}, 'Page.setWebLifecycleState', {state: 'active'}).catch(() => {});
        }
      }
      if (lease?.overlay) {
        lease.overlay.contextId = undefined;
        lease.overlay.point = undefined;
        void this.refreshOverlay(lease);
      }
    }
    if (method === 'Page.navigatedWithinDocument') {
      const lease = this.leaseForTab(tabId);
      if (lease?.overlay && lease.overlay.frameId === params.frameId) {
        lease.overlay.point = undefined;
        void this.refreshOverlay(lease);
      }
    }
    if (method === 'Page.domContentEventFired') {
      const lease = this.leaseForTab(tabId);
      if (lease) void this.refreshOverlay(lease);
    }
    if (method === 'Page.javascriptDialogOpening') {
      // Only auto-accept beforeunload while explicitly closing an agent-created tab.
      if (this.closingTabs.has(tabId) && params.type === 'beforeunload') {
        void this.chrome.debugger.sendCommand({tabId}, 'Page.handleJavaScriptDialog', {accept: true}).catch(() => {});
        return;
      }
      this.dialogs.set(tabId, {url: params.url, type: params.type, documentToken: this.documents.get(tabId)});
      this.dialogWaiters.get(tabId)?.();
    }
    if (method === 'Page.javascriptDialogClosed') {
      this.dialogs.delete(tabId);
      const lease = this.leaseForTab(tabId);
      if (lease) void this.refreshOverlay(lease);
    }
    if (method === 'Page.fileChooserOpened') {
      const waiter = this.fileChooserWaiters.get(tabId);
      if (waiter) {
        this.fileChooserWaiters.delete(tabId);
        waiter({frameId: params.frameId || null, mode: params.mode || 'selectSingle', backendNodeId: params.backendNodeId});
      }
    }
  }
  async detach(tabId, debuggerDetached = false) {
    // Ignore our own debugger detach callback. onRemoved also covers tabs that never attached.
    if (debuggerDetached && !this.attached.has(tabId)) return;
    if (debuggerDetached && this.closingTabs.has(tabId)) {
      this.attached.delete(tabId);
      return;
    }
    const lease = this.leaseForTab(tabId);
    if (!lease) return;
    if (debuggerDetached) this.attached.delete(tabId);
    const cleanup = this.dropLease(lease);
    this.announceDetached(lease);
    await cleanup;
  }
  leaseForTab(tabId) {
    return [...this.leases.values()].find(lease => lease.tabId === tabId);
  }
  titleChanged(tabId, title) {
    const lease = this.leaseForTab(tabId);
    if (!lease || typeof title !== 'string') return;
    lease.title = title.slice(0, 500);
    if ((this.session?.runtimeRevision || 0) < 5) return;
    try { this.send({type: 'event', event: 'tabTitle', tabId, leaseId: lease.leaseId, title: lease.title}); }
    catch { /* The coordinator clears lease metadata on disconnect. */ }
  }
  async remember(id, state, operation) {
    this.journal[id] = {state, operation, at: Date.now()};
    // Entries are bounded. Old actions cannot replay: coordinator retains its durable action journal.
    const entries = Object.entries(this.journal).sort((a, b) => b[1].at - a[1].at).slice(0, 1000);
    this.journal = Object.fromEntries(entries);
    await this.chrome.storage.local.set({journal: this.journal});
  }
  async dispatch(request, live = this.liveToken(request)) {
    if (!this.authenticated(request)) throw fail('unauthorized');
    if (JSON.stringify(request).length > MAX_FRAME || !identifier(request.id) || !chatIdentifier(request.chatId) || !OPERATIONS.has(request.operation)) throw fail('invalid_request');
    const mutation = MUTATIONS.has(request.operation);
    if (mutation && this.journal[request.id]) throw fail('outcome_unknown', this.chrome.i18n?.getMessage('outcomeUnknown') || 'outcome_unknown');
    const p = request.params || {};
    if (!p || typeof p !== 'object' || Array.isArray(p)) throw fail('invalid_params');
    if (mutation) await this.remember(request.id, 'dispatched', request.operation);
    this.assertLive(live);
    let result, held;
    if (request.operation === 'status') result = this.status();
    else if (request.operation === 'list') {
      const tabs = await this.chrome.tabs.query({});
      result = {tabs: tabs.filter(x => !x.incognito && websiteURL(x.url)).slice(0, 300).map(x => ({tabId: x.id, title: x.title?.slice(0, 500), url: x.url?.slice(0, 8192), leased: [...this.leases.values()].some(l => l.tabId === x.id)}))};
    } else if (['open', 'select'].includes(request.operation)) {
      result = await this.acquire(request, live);
      held = this.leases.get(result.leaseId);
      if (!held) throw fail('revoked');
    } else {
      const lease = this.leases.get(request.leaseId);
      if (!lease || lease.chatId !== request.chatId) throw fail('lease_required');
      this.assertLive(live, lease);
      if (request.operation === 'release') {
        if (p.close === true && !lease.created) throw fail('existing_tab_preserved');
        if (p.close === true) {
          await this.closeLeasedTab(lease, live);
        } else {
          await this.revoke(lease.chatId, lease.tabId, false);
          this.assertLive(live);
        }
        result = {released: true, closed: p.close === true};
      } else {
        held = lease;
        const overlay = lease.overlay;
        if (overlay) {
          overlay.active = true;
          overlay.point = undefined;
          if (p.action !== 'dialog') void this.refreshOverlay(lease);
        }
        try { result = await this.operate(request, lease, live); }
        finally {
          if (request.operation === 'upload') delete lease.stagedUpload;
          if (overlay) {
            overlay.active = false;
            if (p.action !== 'dialog') void this.refreshOverlay(lease);
          }
        }
      }
    }
    // A tab revoked during the operation fails it, as its lease is gone; other tabs and chats continue.
    this.assertLive(live, held);
    if (mutation) await this.remember(request.id, 'completed', request.operation);
    this.assertLive(live, held);
    return result;
  }
  // Keep the debugger attached across tabs.remove so beforeunload ("Leave site?") dialogs
  // on agent-created tabs are accepted via CDP instead of hanging tabs.remove until timeout.
  async closeLeasedTab(lease, live) {
    const {tabId} = lease;
    const existingDialog = this.dialogs.get(tabId);
    if (!this.attached.has(tabId)) {
      try {
        await this.attach(lease, live, {wake: false});
      } catch (error) {
        if (error.code === 'revoked') throw error;
        // Best effort: if the tab cannot attach (e.g. debugger conflict), still attempt to close it.
      }
    }
    this.assertLive(live, lease);
    await this.dropLease(lease, {keepDebugger: true});
    this.assertLive(live);
    this.closingTabs.add(tabId);
    try {
      if (existingDialog?.type === 'beforeunload' && this.attached.has(tabId)) {
        try { await this.chrome.debugger.sendCommand({tabId}, 'Page.handleJavaScriptDialog', {accept: true}); }
        catch { /* Dialog may already be closed or tab detached. */ }
      }
      await this.chrome.tabs.remove(tabId);
    } finally {
      this.closingTabs.delete(tabId);
      if (this.attached.delete(tabId)) {
        try { await this.chrome.debugger.detach({tabId}); } catch { /* Tab already closed or detached. */ }
      }
    }
  }
  async openTab(url, preferredWindowId, live, {active = false} = {}) {
    const windows = await this.chrome.windows.getAll({windowTypes: ['normal']});
    this.assertLive(live);
    const normalWindows = windows.filter(win => win.type === 'normal' && !win.incognito && Number.isInteger(win.id));
    const target = (preferredWindowId !== undefined && normalWindows.find(win => win.id === preferredWindowId))
      || normalWindows.find(win => win.focused)
      || normalWindows.find(win => win.state !== 'minimized')
      || normalWindows[0];
    if (target) {
      return this.chrome.tabs.create({url, active, windowId: target.id});
    }
    const createdWindow = await this.chrome.windows.create({url, type: 'normal', focused: false});
    this.assertLive(live);
    const tab = createdWindow?.tabs?.[0] || (Number.isInteger(createdWindow?.id)
      ? (await this.chrome.tabs.query({windowId: createdWindow.id}))[0]
      : undefined);
    if (!tab || !Number.isInteger(tab.id)) throw fail('tab_create_failed');
    return tab;
  }
  async acquire(request, live) {
    const p = request.params;
    if (!identifier(request.leaseId) || this.stopped.has(request.leaseId)) throw fail('invalid_lease');
    const created = request.operation === 'open';
    if (created ? !websiteURL(p.url) : !Number.isInteger(p.tabId)) throw fail('explicit_tab_selection_required');
    if (created && p.active !== undefined && typeof p.active !== 'boolean') throw fail('invalid_params');
    const requested = this.leases.get(request.leaseId);
    if (requested && (created || requested.tabId !== p.tabId || requested.chatId !== request.chatId)) throw fail('lease_exists');
    if (!created && !requested && p.userSelected !== true) throw fail('explicit_tab_selection_required');
    // Chrome removes a group when its last tab closes. Verify the cached group before
    // creating a tab; a failed lookup must not turn into a mutation or a blind retry.
    let groupId = created ? this.groups.get(request.chatId) : undefined;
    let preferredWindowId;
    if (groupId !== undefined) {
      const groups = await this.chrome.tabGroups.query({});
      this.assertLive(live);
      const existingGroup = groups.find(group => group.id === groupId);
      if (!existingGroup) {
        this.groups.delete(request.chatId);
        groupId = undefined;
      } else if (Number.isInteger(existingGroup.windowId)) {
        preferredWindowId = existingGroup.windowId;
      }
    }
    let tab;
    if (created) tab = await this.openTab(p.url, preferredWindowId, live, {active: p.active === true});
    else tab = await this.chrome.tabs.get(p.tabId);
    this.assertLive(live);
    if (tab.incognito || !websiteURL(tab.url || p.url)) throw fail('unsupported_page');
    if (this.detaching.has(tab.id)) throw fail('tab_release_pending');
    const existing = this.leaseForTab(tab.id);
    if (existing) {
      if (existing.chatId !== request.chatId) throw fail('tab_leased_by_another_chat:' + existing.chatId);
      this.assertLive(live, existing);
      return {tabId: tab.id, leaseId: existing.leaseId, url: tab.url, title: tab.title?.slice(0, 500),
        created: existing.created, resumed: true};
    }
    if (requested) throw fail('revoked');
    const lease = {leaseId: request.leaseId, chatId: request.chatId, tabId: tab.id, created, title: tab.title?.slice(0, 500)};
    this.leases.set(lease.leaseId, lease);
    // Existing user tabs are never moved into agent groups.
    if (created) {
      try {
        groupId = await this.chrome.tabs.group({tabIds: [tab.id], ...(groupId === undefined ? {} : {groupId})});
        this.assertLive(live, lease);
        this.groups.set(request.chatId, groupId);
        await this.chrome.tabGroups.update(groupId, {title: `Switchboard ${request.chatId.slice(0, 8)}`, color: 'blue'});
      } catch (error) {
        if (this.leases.get(lease.leaseId) === lease) await this.dropLease(lease);
        if (error.code === 'revoked') throw error;
        try { await this.chrome.tabs.remove(tab.id); } catch { /* Tab may already be closed. */ }
        throw fail('tab_group_failed', error.message);
      }
    }
    this.assertLive(live, lease);
    lease.overlay = {active: false};
    lease.overlay.timer = setInterval(() => { void this.refreshOverlay(lease); }, 5000);
    lease.overlay.timer.unref?.();
    void this.refreshOverlay(lease, true);
    return {tabId: tab.id, leaseId: lease.leaseId, url: tab.url || p.url, title: lease.title, created};
  }
  async command(lease, live, method, params = {}) {
    this.assertLive(live, lease);
    return this.chrome.debugger.sendCommand({tabId: lease.tabId}, method, params);
  }
  // Chrome can leave an input command pending until its JavaScript dialog is handled.
  // Return the observed dialog to the caller so the next authorized request can handle it.
  // The original command is never replayed; its eventual rejection remains consumed.
  async inputCommand(lease, live, method, params) {
    let opened;
    const dialog = new Promise(resolve => { opened = () => resolve(true); });
    this.dialogWaiters.set(lease.tabId, opened);
    try {
      const pending = await Promise.race([
        this.command(lease, live, method, params).then(() => false), dialog
      ]);
      this.assertLive(live, lease);
      return pending;
    } finally {
      if (this.dialogWaiters.get(lease.tabId) === opened) this.dialogWaiters.delete(lease.tabId);
    }
  }
  async attach(lease, live, {wake = true} = {}) {
    const {tabId} = lease;
    this.assertLive(live, lease);
    if (this.attaching.has(tabId)) return this.attaching.get(tabId);
    if (this.attached.has(tabId)) return;
    const attachment = (async () => {
      await this.attachDebugger(lease, live);
      await this.command(lease, live, 'Page.enable');
      if (wake) await this.wakeBackgroundTab(lease, live);
    })();
    this.attaching.set(tabId, attachment);
    try { await attachment; } finally { this.attaching.delete(tabId); }
  }
  // Keep leased background tabs active and focused in Blink without switching Chrome tabs or OS focus.
  async wakeBackgroundTab(lease, live) {
    for (const [method, params] of [
      ['Emulation.setFocusEmulationEnabled', {enabled: true}],
      ['Page.setWebLifecycleState', {state: 'active'}]
    ]) {
      try {
        await this.command(lease, live, method, params);
      } catch (error) {
        if (error.code === 'revoked') throw error;
        // Best-effort: unsupported targets or older Chrome versions must not fail debugger attach.
      }
    }
  }
  async attachDebugger(lease, live) {
    const {tabId} = lease;
    try { await this.chrome.debugger.attach({tabId}, '1.3'); }
    catch (error) { throw fail('debugger_conflict', error.message); }
    try { this.assertLive(live, lease); }
    catch (error) {
      try { await this.chrome.debugger.detach({tabId}); } catch {}
      throw error;
    }
    this.attached.add(tabId);
  }
  async world(lease, live, frameId) {
    const tree = await this.command(lease, live, 'Page.getFrameTree');
    const frames = [];
    const visit = (node, depth) => {
      if (depth > 3 || frames.length >= 50) return;
      frames.push({frameId: node.frame.id, url: node.frame.url, name: node.frame.name || '', main: depth === 0});
      for (const child of node.childFrames || []) visit(child, depth + 1);
    };
    visit(tree.frameTree, 0);
    const frame = frameId ? frames.find(x => x.frameId === frameId) : frames[0];
    if (!frame || !websiteURL(frame.url)) throw fail('unsupported_frame');
    const world = await this.command(lease, live, 'Page.createIsolatedWorld', {frameId: frame.frameId, worldName: 'Switchboard bounded tools v1'});
    return {contextId: world.executionContextId, frame, frames};
  }
  async evaluate(lease, live, contextId, fn, args) {
    const result = await this.command(lease, live, 'Runtime.evaluate', {
      contextId, expression: pageCall(fn, args), returnByValue: true, awaitPromise: false, timeout: 3000});
    if (result.exceptionDetails) throw pageError(result.exceptionDetails);
    return result.result?.value;
  }
  // Background DOM input with a CDP user gesture; yields cleanly if the action opens a JS dialog.
  async evaluateInput(lease, live, contextId, fn, args) {
    let opened;
    const dialog = new Promise(resolve => { opened = () => resolve({dialogPending: true}); });
    this.dialogWaiters.set(lease.tabId, opened);
    try {
      const out = await Promise.race([
        this.command(lease, live, 'Runtime.evaluate', {
          contextId, expression: pageCall(fn, args),
          returnByValue: true, awaitPromise: true, userGesture: true, timeout: 3000
        }).then(result => ({dialogPending: false, result})),
        dialog
      ]);
      this.assertLive(live, lease);
      if (out.dialogPending) return {dialogPending: true};
      if (out.result?.exceptionDetails) throw pageError(out.result.exceptionDetails);
      return {dialogPending: false, value: out.result?.result?.value};
    } finally {
      if (this.dialogWaiters.get(lease.tabId) === opened) this.dialogWaiters.delete(lease.tabId);
    }
  }
  async callFunctionOn(lease, live, objectId, fn, args) {
    const result = await this.command(lease, live, 'Runtime.callFunctionOn', {
      objectId, functionDeclaration: fn.toString(), arguments: [{value: args}], returnByValue: true, awaitPromise: false});
    if (result.exceptionDetails) throw pageError(result.exceptionDetails);
    return result.result?.value;
  }
  stageChunk(message, live = this.liveToken(message)) {
    if (!this.authenticated(message)) throw fail('unauthorized');
    if (this.quarantined) throw fail('previous_operation_still_pending');
    if (!identifier(message.id) || !chatIdentifier(message.chatId) || !identifier(message.leaseId) || !identifier(message.uploadId)) {
      throw fail('invalid_request');
    }
    const lease = this.leases.get(message.leaseId);
    if (!lease || lease.chatId !== message.chatId) throw fail('lease_required');
    this.assertLive(live, lease);
    const {uploadId, fileIndex, totalFiles, chunkIndex, totalChunks, name, mimeType, base64} = message;
    if (!Number.isInteger(totalFiles) || totalFiles < 1 || totalFiles > MAX_UPLOAD_FILES ||
        !Number.isInteger(fileIndex) || fileIndex < 0 || fileIndex >= totalFiles ||
        !Number.isInteger(totalChunks) || totalChunks < 1 || totalChunks > MAX_UPLOAD_CHUNKS_PER_FILE ||
        !Number.isInteger(chunkIndex) || chunkIndex < 0 || chunkIndex >= totalChunks ||
        !validFileName(name) || typeof mimeType !== 'string' || mimeType.length > 150 || !validBase64(base64)) {
      throw fail('invalid_file');
    }
    const bytes = base64Bytes(base64);
    let staged = lease.stagedUpload;
    if (!staged || staged.uploadId !== uploadId) {
      staged = lease.stagedUpload = {uploadId, totalFiles, files: Array.from({length: totalFiles}, () => null), totalBytes: 0};
    }
    if (staged.totalFiles !== totalFiles) throw fail('invalid_file');
    if (staged.totalBytes + bytes > MAX_STAGED_UPLOAD_BYTES) {
      delete lease.stagedUpload;
      throw fail('upload_too_large');
    }
    let entry = staged.files[fileIndex];
    if (!entry) {
      if (chunkIndex !== 0) throw fail('invalid_file');
      entry = staged.files[fileIndex] = {name, mimeType, totalChunks, chunks: []};
    } else if (entry.name !== name || entry.mimeType !== mimeType || entry.totalChunks !== totalChunks || entry.chunks.length !== chunkIndex) {
      throw fail('invalid_file');
    }
    entry.chunks.push(base64);
    staged.totalBytes += bytes;
    return {staged: true};
  }
  takeUploadPayload(lease, p) {
    if (p.files !== undefined) {
      validateFiles(p.files);
      return {inline: true, files: p.files, fileCount: p.files.length};
    }
    const staged = lease.stagedUpload;
    delete lease.stagedUpload;
    if (!staged || staged.uploadId !== p.uploadId || staged.files.length !== staged.totalFiles ||
        staged.files.some(entry => !entry || entry.chunks.length !== entry.totalChunks)) {
      throw fail('upload_stage_missing');
    }
    return {inline: false, files: staged.files, fileCount: staged.files.length};
  }
  async prepareUploadArg(lease, live, contextId, payload) {
    if (payload.inline) return {files: payload.files};
    const stageId = crypto.randomUUID();
    try {
      for (let fileIndex = 0; fileIndex < payload.files.length; fileIndex++) {
        const entry = payload.files[fileIndex];
        for (const base64 of entry.chunks) {
          await this.evaluate(lease, live, contextId, stageUploadChunk, {
            stageId, fileIndex, name: entry.name, mimeType: entry.mimeType, base64
          });
        }
      }
      return {stageId};
    } catch (error) {
      await this.clearUploadStage(lease, contextId, stageId);
      throw error;
    }
  }
  async clearUploadStage(lease, contextId, stageId) {
    if (!this.attached.has(lease.tabId)) return;
    try {
      await this.chrome.debugger.sendCommand({tabId: lease.tabId}, 'Runtime.evaluate', {
        contextId, expression: `(${stageUploadChunk.toString()})(${JSON.stringify({stageId, clear: true})})`, timeout: 500
      });
    } catch { /* Detached or navigated context already cleared the staging map. */ }
  }
  async uploadToInput(lease, live, world, p, payload, input, method) {
    if (!input.multiple && payload.fileCount !== 1) throw fail('single_file_required');
    const arg = await this.prepareUploadArg(lease, live, world.contextId, payload);
    try {
      const uploaded = await this.evaluate(lease, live, world.contextId, installUpload, {
        ref: input.ref, documentToken: p.documentToken, ...arg
      });
      return {...uploaded, method, observationRequired: true};
    } finally {
      if (arg.stageId) await this.clearUploadStage(lease, world.contextId, arg.stageId);
    }
  }
  async uploadFiles(lease, live, world, tab, p) {
    const payload = this.takeUploadPayload(lease, p);
    const byPoint = p.x !== undefined;
    if (!byPoint) {
      const direct = await this.evaluate(lease, live, world.contextId, resolveFileInput, {
        ref: p.ref, documentToken: p.documentToken
      });
      if (direct.direct) return this.uploadToInput(lease, live, world, p, payload, direct, 'direct');
    }
    // No direct file field behind the target (a button that opens a hidden or detached input, or x,y):
    // intercept Chrome's file chooser, click the target, and attach the approved bytes to the opened input.
    let point;
    let classified = {};
    if (byPoint) {
      point = await this.mapPoint(lease, live, world, p);
      classified = await this.classifyPoint(lease, live, world, point, {allowFileInput: true});
    } else {
      const offset = world.frame.main ? {x: 0, y: 0} : await this.frameOffset(lease, live, world.frame);
      const found = await this.evaluate(lease, live, world.contextId, resolveElement, {
        ref: p.ref, documentToken: p.documentToken
      });
      point = {x: found.x + offset.x, y: found.y + offset.y};
    }
    await this.assertInViewport(lease, live, point);
    if (byPoint && classified.classified === false && !tab.active) {
      throw fail('active_tab_required', 'active_tab_required: cross-origin iframe coordinates cannot be clicked while the tab is in the background');
    }
    await this.evaluate(lease, live, world.contextId, watchFileInput, {durationMs: this.fileChooserTimeoutMs});
    let resolveChooser;
    const chooserPromise = new Promise(resolve => { resolveChooser = resolve; });
    this.fileChooserWaiters.set(lease.tabId, resolveChooser);
    await this.command(lease, live, 'Page.setInterceptFileChooserDialog', {enabled: true});
    let chooser = null;
    let dialogOpened = false;
    try {
      this.markPointer(lease, world.frame, point, p.documentToken);
      if (byPoint && classified.classified === false) {
        for (const event of mouseEvents(point, 'left', 1)) {
          if (await this.inputCommand(lease, live, 'Input.dispatchMouseEvent', event)) {
            dialogOpened = true;
            break;
          }
        }
      } else {
        const res = await this.evaluateInput(lease, live, world.contextId, domClick,
          byPoint ? {x: point.x, y: point.y, button: 'left', count: 1, allowFileInput: true}
            : {ref: p.ref, documentToken: p.documentToken, button: 'left', count: 1, allowFileInput: true});
        if (res.dialogPending) dialogOpened = true;
      }
      if (!dialogOpened) {
        let timer;
        chooser = await Promise.race([
          chooserPromise,
          new Promise(resolve => { timer = setTimeout(() => resolve(null), this.fileChooserTimeoutMs); })
        ]);
        clearTimeout(timer);
      }
    } finally {
      if (this.fileChooserWaiters.get(lease.tabId) === resolveChooser) this.fileChooserWaiters.delete(lease.tabId);
      if (this.attached.has(lease.tabId)) {
        try { await this.chrome.debugger.sendCommand({tabId: lease.tabId}, 'Page.setInterceptFileChooserDialog', {enabled: false}); }
        catch { /* Detached or closed tab already cleared interception. */ }
      }
    }
    if (dialogOpened) return {dialogPending: true, observationRequired: true};
    this.assertLive(live, lease);
    if (!chooser) {
      const clicked = await this.evaluate(lease, live, world.contextId, resolveFileInput, {
        clicked: true, documentToken: p.documentToken
      });
      if (clicked.direct) return this.uploadToInput(lease, live, world, p, payload, clicked, 'clicked_input');
      throw fail('no_file_chooser_opened', 'no_file_chooser_opened: the click was sent, but no file chooser opened; nothing was uploaded. Read the page again and target the upload button or file field.');
    }
    if (!Number.isInteger(chooser.backendNodeId)) {
      throw fail('file_chooser_unsupported', 'file_chooser_unsupported: the page opened a file picker without a file input element; manual upload is required.');
    }
    if (chooser.mode === 'selectSingle' && payload.fileCount !== 1) throw fail('single_file_required');
    const targetWorld = chooser.frameId && chooser.frameId !== world.frame.frameId
      ? await this.world(lease, live, chooser.frameId) : world;
    await this.command(lease, live, 'DOM.enable');
    const resolved = await this.command(lease, live, 'DOM.resolveNode', {
      backendNodeId: chooser.backendNodeId, executionContextId: targetWorld.contextId
    });
    const objectId = resolved?.object?.objectId;
    if (!objectId) throw fail('file_input_unavailable');
    const arg = await this.prepareUploadArg(lease, live, targetWorld.contextId, payload);
    try {
      const uploaded = await this.callFunctionOn(lease, live, objectId, installUploadNode, arg);
      return {...uploaded, method: 'chooser', observationRequired: true};
    } finally {
      if (arg.stageId) await this.clearUploadStage(lease, targetWorld.contextId, arg.stageId);
      try { await this.chrome.debugger.sendCommand({tabId: lease.tabId}, 'Runtime.releaseObject', {objectId}); } catch {}
    }
  }
  async refreshOverlay(lease, attachForNewLease = false) {
    const overlay = lease.overlay;
    if (!overlay || !this.session || this.leases.get(lease.leaseId) !== lease || this.dialogs.has(lease.tabId)) return;
    if (overlay.pending) {
      overlay.dirty = true;
      return;
    }
    overlay.pending = true;
    const live = this.liveToken(lease);
    try {
      if (!this.attached.has(lease.tabId)) {
        if (!attachForNewLease) return;
        const tab = await this.chrome.tabs.get(lease.tabId);
        this.assertLive(live, lease);
        if (!websiteURL(tab.url) || tab.incognito) return;
        await this.attach(lease, live);
      }
      if (overlay.contextId === undefined) {
        const world = await this.world(lease, live);
        overlay.contextId = world.contextId;
        overlay.frameId = world.frame.frameId;
      }
      const label = this.chrome.i18n?.getMessage(overlay.active ? 'tabOverlayActive' : 'tabOverlayIdle') || 'Switchboard';
      await this.evaluate(lease, live, overlay.contextId, renderTabOverlay, {active: overlay.active, point: overlay.point, label});
    } catch {
      // Transient navigation, debugger conflicts and unsupported pages do not change tool outcomes.
      overlay.contextId = undefined;
    } finally {
      overlay.pending = false;
      if (overlay.dirty) {
        overlay.dirty = false;
        void this.refreshOverlay(lease);
      }
    }
  }
  async removeOverlay(tabId, overlay) {
    if (overlay?.contextId === undefined) return;
    // The lease is already revoked. Remove only the fixed indicator in its last isolated world.
    let timeout;
    try {
      await Promise.race([
        this.chrome.debugger.sendCommand({tabId}, 'Runtime.evaluate', {
          contextId: overlay.contextId, expression: `(${renderTabOverlay.toString()})({"remove":true})`, timeout: 300
        }),
        new Promise(resolve => { timeout = setTimeout(resolve, 300); })
      ]);
    } catch { /* Closed or replaced documents discard the indicator. Other failures expire locally. */ }
    finally { clearTimeout(timeout); }
  }
  markPointer(lease, frame, point, documentToken) {
    // Element coordinates from a subframe can be approximate (e.g. CSS transforms).
    if (!frame.main || !lease.overlay) return;
    lease.overlay.point = {x: point.x, y: point.y, documentToken, expires: Date.now() + 900};
    void this.refreshOverlay(lease);
  }
  async operate(request, lease, live) {
    const p = request.params;
    if (request.operation === 'input') validateInput(p);
    if (request.operation === 'upload') validateUpload(p);
    if (['read', 'screenshot'].includes(request.operation) && p.waitSeconds !== undefined &&
        !(Number.isFinite(p.waitSeconds) && p.waitSeconds >= 0.1 && p.waitSeconds <= 10)) throw fail('invalid_wait_seconds');
    if (['read', 'screenshot'].includes(request.operation) && p.activate !== undefined && typeof p.activate !== 'boolean') {
      throw fail('invalid_params');
    }
    const tab = await this.chrome.tabs.get(lease.tabId);
    if (!websiteURL(tab.url)) throw fail('unsupported_page');
    if (p.expectedURL && p.expectedURL !== tab.url) throw fail('stale_navigation');
    const isMutation = ['input', 'upload'].includes(request.operation);
    if (isMutation && (!p.expectedURL || !identifier(p.documentToken))) throw fail('observation_required');
    await this.attach(lease, live);
    if (p.action !== 'dialog') void this.refreshOverlay(lease);
    if (request.operation === 'input' && p.action === 'dialog') {
      const dialog = this.dialogs.get(lease.tabId);
      if (!dialog || dialog.documentToken !== p.documentToken || dialog.url !== p.expectedURL) throw fail('dialog_observation_required');
      if (typeof p.accept !== 'boolean' || (p.promptText && (typeof p.promptText !== 'string' || p.promptText.length > 5000))) throw fail('invalid_dialog');
      await this.command(lease, live, 'Page.handleJavaScriptDialog', {accept: p.accept, promptText: p.promptText || ''});
      return {handled: true};
    }
    if (['read', 'screenshot'].includes(request.operation) && p.activate === true && !tab.active) {
      // Explicit opt-in for pages (e.g. video/WebGL players) that stall while document.visibilityState === 'hidden'.
      await this.chrome.tabs.update(lease.tabId, {active: true});
      this.assertLive(live, lease);
    }
    if (p.waitSeconds !== undefined) {
      // A bounded pause before observing, for pages that are still loading or animating.
      await new Promise(resolve => setTimeout(resolve, p.waitSeconds * 1000));
      this.assertLive(live, lease);
    }
    if (request.operation === 'screenshot') return this.screenshot(lease, live, p);
    const world = await this.world(lease, live, p.frameId);
    if (['read', 'find', 'verify'].includes(request.operation)) {
      if (request.operation === 'find' && (typeof p.query !== 'string' || !p.query.trim() || p.query.length > 500)) throw fail('query_required');
      const result = await this.evaluate(lease, live, world.contextId, observePage, {query: p.query, controlsOnly: p.controlsOnly === true});
      if (world.frame.main) this.documents.set(lease.tabId, result.documentToken);
      return {...result, tabId: lease.tabId, frameId: world.frame.frameId, frames: world.frames};
    }
    // Check the actual observed document in the isolated world immediately before every input.
    const current = await this.evaluate(lease, live, world.contextId, pageInfo, {});
    if (current.documentToken !== p.documentToken) throw fail('stale_document');
    if (p.expectedURL !== tab.url) throw fail('stale_navigation');
    if (request.operation === 'upload') {
      return this.uploadFiles(lease, live, world, tab, p);
    }
    if (request.operation !== 'input') throw fail('unsupported_operation');
    // Element positions inside a frame are local to it; Chrome dispatches input in main-viewport CSS pixels.
    const offset = world.frame.main ? {x: 0, y: 0} : await this.frameOffset(lease, live, world.frame);
    if (p.action === 'batch') {
      const results = [];
      for (let i = 0; i < p.steps.length; i++) {
        const step = p.steps[i];
        try {
          if (i > 0) {
            this.assertLive(live, lease);
            const liveTab = await this.chrome.tabs.get(lease.tabId);
            if (liveTab.url !== p.expectedURL) throw fail('stale_navigation');
            const liveInfo = await this.evaluate(lease, live, world.contextId, pageInfo, {});
            if (liveInfo.documentToken !== p.documentToken) throw fail('stale_document');
          }
          const stepParams = {...step, expectedURL: p.expectedURL, documentToken: p.documentToken, frameId: p.frameId};
          const res = await this.executeSingleInput(lease, live, world, offset, stepParams, null, false, tab);
          results.push({index: i, action: step.action, ref: step.ref, ...(res.selected ? {selected: res.selected} : {}),
            ...(res.unchanged ? {unchanged: true} : {}), ...(res.dialogPending ? {dialogPending: true} : {})});
          if (res.dialogPending) {
            return {performed: 'batch', completed: i + 1, total: p.steps.length, dialogPending: true, results, observationRequired: true};
          }
        } catch (error) {
          if (i === 0) throw error;
          return {performed: 'batch', completed: i, total: p.steps.length, stoppedAt: i,
            error: error.code || error.message || 'operation_failed', results, observationRequired: true};
        }
      }
      return {performed: 'batch', completed: p.steps.length, total: p.steps.length, results, observationRequired: true};
    }
    const byPoint = p.x !== undefined;
    // Coordinates are pixels of the latest screenshot of the whole tab: map them before anything can scroll.
    const shotPoint = byPoint || (p.action === 'scroll' && !p.ref) ? await this.mapPoint(lease, live, world, p) : null;
    if (p.action === 'scroll_to') {
      const found = await this.evaluate(lease, live, world.contextId, resolveElement, {ref: p.ref, documentToken: p.documentToken, allowObscured: true, allowDisabled: true});
      return {performed: p.action, x: found.x + offset.x, y: found.y + offset.y, observationRequired: true, screenshotStale: true};
    }
    // Never activate the tab or foreground Chrome: run DOM input silently in the leased tab's isolated world.
    return this.executeSingleInput(lease, live, world, offset, p, shotPoint, true, tab);
  }
  async executeSingleInput(lease, live, world, offset, p, shotPoint, includeOptions, tab) {
    const byPoint = p.x !== undefined;
    const resolve = async (args) => {
      const found = await this.evaluate(lease, live, world.contextId, resolveElement, {ref: p.ref, documentToken: p.documentToken, ...args});
      return {...found, x: found.x + offset.x, y: found.y + offset.y};
    };
    const pending = {dialogPending: true, observationRequired: true};
    const extra = {};
    if (POINTER[p.action] || p.action === 'set_value') {
      let point;
      if (p.action === 'set_value' && typeof p.value === 'string') {
        const chosen = await this.evaluate(lease, live, world.contextId, selectOption, {ref: p.ref, documentToken: p.documentToken, value: p.value});
        return {performed: p.action, ...chosen, observationRequired: true};
      }
      if (p.action === 'set_value') {
        const found = await resolve({click: true});
        if (found.checked === undefined) throw fail('ref_is_not_checkable');
        if (found.checked === p.checked) return {performed: p.action, unchanged: true, checked: found.checked, observationRequired: true};
        if (found.type === 'radio' && p.checked === false) throw fail('radio_cannot_be_unchecked');
        point = found;
      } else if (byPoint) {
        point = shotPoint;
        Object.assign(extra, await this.classifyPoint(lease, live, world, point));
      } else {
        point = await resolve({click: true});
      }
      await this.assertInViewport(lease, live, point);
      this.markPointer(lease, world.frame, point, p.documentToken);
      const [button, count] = POINTER[p.action] || POINTER.click;
      if (byPoint && extra.classified === false) {
        if (!tab?.active) {
          throw fail('active_tab_required', 'active_tab_required: cross-origin iframe coordinates cannot be clicked while the tab is in the background');
        }
        for (const event of mouseEvents(point, button, count)) {
          if (await this.inputCommand(lease, live, 'Input.dispatchMouseEvent', event)) return pending;
        }
      } else {
        const res = await this.evaluateInput(lease, live, world.contextId, domClick,
          byPoint ? {x: point.x, y: point.y, button, count} : {ref: p.ref, documentToken: p.documentToken, button, count});
        if (res.dialogPending) return pending;
      }
    } else if (p.action === 'type') {
      if (p.ref) {
        const point = await resolve({click: true});
        await this.assertInViewport(lease, live, point);
        this.markPointer(lease, world.frame, point, p.documentToken);
        const res = await this.evaluateInput(lease, live, world.contextId, domType, {ref: p.ref, documentToken: p.documentToken, text: p.text});
        if (res.dialogPending) return pending;
      } else {
        const focusCtx = await this.assertFocus(lease, live, world, {editable: true});
        const res = await this.evaluateInput(lease, live, focusCtx, domType, {text: p.text});
        if (res.dialogPending) return pending;
      }
    } else if (p.action === 'key') {
      const [down] = keyEvents(p.key);
      let targetCtx = world.contextId;
      if (p.ref) await resolve({focus: true, allowObscured: true});
      // A printable key would type into the focused element: the same sensitive-field rule as type.
      else if (down.text) targetCtx = await this.assertFocus(lease, live, world, {});
      const res = await this.evaluateInput(lease, live, targetCtx, domKey, {
        ref: p.ref, documentToken: p.documentToken, key: down.key, code: down.code,
        keyCode: down.windowsVirtualKeyCode, modifiers: down.modifiers, text: down.text || null,
        command: down.commands?.[0] || null
      });
      if (res.dialogPending) return pending;
    } else if (p.action === 'scroll') {
      const point = p.ref ? await resolve({allowObscured: true, allowDisabled: true}) : shotPoint;
      this.markPointer(lease, world.frame, point, p.documentToken);
      await this.evaluate(lease, live, world.contextId, domScroll, p.ref
        ? {ref: p.ref, documentToken: p.documentToken, deltaX: p.deltaX || 0, deltaY: p.deltaY || 0}
        : {x: shotPoint.x, y: shotPoint.y, deltaX: p.deltaX || 0, deltaY: p.deltaY || 0});
      return {performed: p.action, observationRequired: true, screenshotStale: true};
    } else throw fail('unsupported_input');
    if (includeOptions && ['click', 'type', 'key'].includes(p.action)) {
      try {
        const combo = await this.evaluate(lease, live, world.contextId, readComboboxOptions, {ref: p.ref, documentToken: p.documentToken});
        if (combo?.options?.length) {
          extra.options = combo.options;
          if (combo.optionsCount > combo.options.length) extra.optionsCount = combo.optionsCount;
        }
      } catch { /* Best-effort combobox options snapshot; never fails a completed input. */ }
    }
    return {performed: p.action, ...extra, observationRequired: true};
  }
  async viewport(lease, live) {
    const metrics = await this.command(lease, live, 'Page.getLayoutMetrics');
    const viewport = metrics.cssVisualViewport || metrics.visualViewport;
    if (!viewport || !(viewport.clientWidth > 0) || !(viewport.clientHeight > 0)) throw fail('empty_viewport');
    return viewport;
  }
  async screenshot(lease, live, p) {
    const world = await this.world(lease, live);
    const info = await this.evaluate(lease, live, world.contextId, pageInfo, {});
    const viewport = await this.viewport(lease, live);
    const ratio = Number.isFinite(info.devicePixelRatio) && info.devicePixelRatio > 0 ? info.devicePixelRatio : 1;
    let region = {x: viewport.pageX, y: viewport.pageY, width: viewport.clientWidth, height: viewport.clientHeight};
    let zoom = null;
    if (p.clip !== undefined) {
      // Zoom: a region of the latest full screenshot, in its pixels, at up to native resolution.
      const c = p.clip;
      if (!c || typeof c !== 'object' || !['x', 'y', 'width', 'height'].every(k => Number.isFinite(c[k])) || c.width < 1 || c.height < 1) throw fail('invalid_clip');
      const shot = this.currentShot(lease, info, viewport);
      if (c.x < 0 || c.y < 0 || c.x + c.width > shot.imageWidth || c.y + c.height > shot.imageHeight) throw fail('clip_outside_screenshot');
      const sx = shot.cssWidth / shot.imageWidth, sy = shot.cssHeight / shot.imageHeight;
      region = {x: viewport.pageX + c.x * sx, y: viewport.pageY + c.y * sy, width: c.width * sx, height: c.height * sy};
      zoom = {x: c.x, y: c.y, width: c.width, height: c.height};
    }
    const scale = Math.min(1, MAX_IMAGE_SIDE / (Math.max(region.width, region.height) * ratio));
    const result = await this.command(lease, live, 'Page.captureScreenshot', {format: 'jpeg', quality: 60,
      captureBeyondViewport: false, clip: {...region, scale}});
    if (typeof result.data !== 'string' || result.data.length > 700000) throw fail('screenshot_too_large');
    const size = jpegSize(result.data);
    if (!size) throw fail('screenshot_format_unknown');
    const metadata = {width: size.width, height: size.height, url: info.url, documentToken: info.documentToken,
      viewport: {width: viewport.clientWidth, height: viewport.clientHeight}};
    if (zoom) return {mimeType: 'image/jpeg', base64: result.data, ...metadata, zoom,
      note: 'Zoomed region. Coordinates for input stay pixels of the latest full screenshot.'};
    this.shots.set(lease.tabId, {imageWidth: size.width, imageHeight: size.height, cssWidth: viewport.clientWidth,
      cssHeight: viewport.clientHeight, pageX: viewport.pageX, pageY: viewport.pageY, documentToken: info.documentToken, url: info.url});
    return {mimeType: 'image/jpeg', base64: result.data, ...metadata};
  }
  // The stored mapping, only while the same document shows the same viewport (size and scroll position).
  currentShot(lease, info, viewport) {
    const shot = this.shots.get(lease.tabId);
    if (!shot) throw fail('screenshot_required', 'screenshot_required: take a screenshot first; x,y are pixels of the latest screenshot');
    const same = (a, b, tolerance) => Math.abs(a - b) <= tolerance;
    if (shot.documentToken !== info.documentToken || shot.url !== info.url || !same(shot.cssWidth, viewport.clientWidth, 0.5) ||
        !same(shot.cssHeight, viewport.clientHeight, 0.5) || !same(shot.pageX, viewport.pageX, 1) || !same(shot.pageY, viewport.pageY, 1)) {
      throw fail('screenshot_stale', 'screenshot_stale: the page scrolled, resized or changed since the latest screenshot; take a new one');
    }
    return shot;
  }
  async mapPoint(lease, live, world, p) {
    if (!world.frame.main) throw fail('coordinates_are_tab_pixels', 'coordinates_are_tab_pixels: omit frameId with x,y');
    const viewport = await this.viewport(lease, live);
    if (p.x === undefined) return {x: viewport.clientWidth / 2, y: viewport.clientHeight / 2};
    const info = await this.evaluate(lease, live, world.contextId, pageInfo, {});
    const shot = this.currentShot(lease, info, viewport);
    if (p.x < 0 || p.y < 0 || p.x > shot.imageWidth || p.y > shot.imageHeight) throw fail('coordinates_outside_screenshot');
    return {x: p.x * shot.cssWidth / shot.imageWidth, y: p.y * shot.cssHeight / shot.imageHeight};
  }
  async assertInViewport(lease, live, point) {
    const viewport = await this.viewport(lease, live);
    if (!(point.x >= 0 && point.y >= 0 && point.x <= viewport.clientWidth && point.y <= viewport.clientHeight)) throw fail('element_outside_viewport');
  }
  // Top-viewport CSS content box {x, y, width, height} of a frame's owner element.
  async frameOffset(lease, live, frame) {
    let owner;
    try { owner = await this.command(lease, live, 'DOM.getFrameOwner', {frameId: frame.frameId}); }
    catch (error) {
      if (error.code === 'revoked') throw error;
      throw fail('frame_input_unsupported', this.chrome.i18n?.getMessage('frameInputUnsupported') || error.message);
    }
    const box = await this.command(lease, live, 'DOM.getBoxModel', {backendNodeId: owner.backendNodeId});
    const quad = box?.model?.content;
    if (!Array.isArray(quad) || quad.length < 8 || !quad.every(Number.isFinite)) throw fail('frame_position_unknown');
    return {x: quad[0], y: quad[1], width: quad[2] - quad[0], height: quad[5] - quad[1]};
  }
  // Risk of the element under a top-viewport point: sensitive fields and (for click) file inputs are refused.
  async classifyPoint(lease, live, world, point, {allowFileInput = false} = {}) {
    let found = await this.evaluate(lease, live, world.contextId, inspectPoint, point);
    if (found.crossFrame) {
      found = null;
      // The innermost frame whose box contains the point, when this tab's debugger can enter it.
      let best = null;
      for (const frame of world.frames.filter(x => !x.main)) {
        try {
          const offset = await this.frameOffset(lease, live, frame);
          const area = offset.width * offset.height;
          if (point.x >= offset.x && point.y >= offset.y && point.x <= offset.x + offset.width && point.y <= offset.y + offset.height &&
              (!best || area < best.area)) best = {frame, offset, area};
        } catch (error) { if (error.code === 'revoked') throw error; }
      }
      if (best) {
        try {
          const inner = await this.world(lease, live, best.frame.frameId);
          found = await this.evaluate(lease, live, inner.contextId, inspectPoint, {x: point.x - best.offset.x, y: point.y - best.offset.y});
          if (found.crossFrame) found = null;
        } catch (error) { if (error.code === 'revoked') throw error; found = null; }
      }
      // A frame in another process cannot be inspected: click it, but say so.
      if (!found) return {classified: false};
    }
    if (found.sensitive) throw fail('sensitive_input');
    if (found.file && !allowFileInput) throw fail('file_input_use_upload', 'file_input_use_upload: a click would open the native file picker; use upload with the field ref');
    return {};
  }
  // The focused element must be a verifiable, non-sensitive target before text or printable keys go to it.
  async assertFocus(lease, live, world, {editable}) {
    let focus = await this.evaluate(lease, live, world.contextId, inspectFocus, {});
    let contextId = world.contextId;
    if (focus.crossFrame) {
      focus = null;
      for (const frame of world.frames.filter(x => !x.main)) {
        try {
          const inner = await this.world(lease, live, frame.frameId);
          const found = await this.evaluate(lease, live, inner.contextId, inspectFocus, {});
          if (found.focused && !found.crossFrame) { focus = found; contextId = inner.contextId; break; }
        } catch (error) { if (error.code === 'revoked') throw error; }
      }
      if (!focus) throw fail('focused_element_unverified', 'focused_element_unverified: focus is in a frame this tab cannot inspect; use a ref');
    }
    if (!focus.focused) throw fail('no_focused_element', 'no_focused_element: click the field first or pass its ref');
    if (focus.sensitive) throw fail('sensitive_input');
    if (editable && !focus.editable) throw fail('focused_element_not_editable');
    return contextId;
  }
}

// Validate every input argument before Chrome is touched.
export function validateInput(p) {
  if (!INPUT_ACTIONS.has(p.action)) throw fail('unsupported_input');
  const ref = p.ref !== undefined;
  const point = p.x !== undefined || p.y !== undefined;
  if (ref && !/^ref_\d{1,9}$/.test(p.ref)) throw fail('invalid_ref');
  if (point && !(Number.isFinite(p.x) && Number.isFinite(p.y))) throw fail('invalid_coordinates');
  if (ref && point) throw fail('use_either_ref_or_coordinates');
  if (p.action === 'batch') {
    if (ref || point) throw fail('batch_uses_steps_only');
    if (!Array.isArray(p.steps) || p.steps.length < 1 || p.steps.length > 15) throw fail('invalid_batch_steps');
    for (const step of p.steps) {
      if (!step || typeof step !== 'object' || !BATCH_STEP_ACTIONS.has(step.action)) throw fail('invalid_batch_step');
      if (step.x !== undefined || step.y !== undefined) throw fail('coordinates_not_supported');
      if (typeof step.ref !== 'string' || !/^ref_\d{1,9}$/.test(step.ref)) throw fail('ref_required');
      if (step.action === 'type' && (typeof step.text !== 'string' || !step.text.length || step.text.length > 5000)) throw fail('text_too_large');
      if (step.action === 'key' && !keyEvents(step.key)) throw fail('unsupported_key');
      if (step.action === 'set_value' && !((typeof step.value === 'string' && step.value.length > 0 && step.value.length <= 500 && step.checked === undefined) ||
          (typeof step.checked === 'boolean' && step.value === undefined))) throw fail('value_or_checked_required');
    }
    return;
  }
  if (POINTER[p.action] && !ref && !point) throw fail('ref_or_coordinates_required');
  if (['type', 'key', 'scroll_to', 'set_value'].includes(p.action) && point) throw fail('coordinates_not_supported');
  if (['scroll_to', 'set_value'].includes(p.action) && !ref) throw fail('ref_required');
  if (p.action === 'type' && (typeof p.text !== 'string' || !p.text.length || p.text.length > 5000)) throw fail('text_too_large');
  if (p.action === 'key' && !keyEvents(p.key)) throw fail('unsupported_key');
  if (p.action === 'scroll' && !([p.deltaX || 0, p.deltaY || 0].every(v => Number.isFinite(v) && Math.abs(v) <= 5000) && (p.deltaX || p.deltaY))) throw fail('invalid_scroll');
  if (p.action === 'set_value' && !((typeof p.value === 'string' && p.value.length > 0 && p.value.length <= 500 && p.checked === undefined) ||
      (typeof p.checked === 'boolean' && p.value === undefined))) throw fail('value_or_checked_required');
}

// Ordered Input.dispatchMouseEvent parameters in CSS pixels; count 2 and 3 are double and triple clicks.
export function mouseEvents(point, button, count) {
  const held = button === 'right' ? 2 : 1;
  const events = [{type: 'mouseMoved', x: point.x, y: point.y, button: 'none', buttons: 0}];
  for (let n = 1; n <= count; n++) {
    events.push({type: 'mousePressed', x: point.x, y: point.y, button, buttons: held, clickCount: n},
      {type: 'mouseReleased', x: point.x, y: point.y, button, buttons: 0, clickCount: n});
  }
  return events;
}

// Closed key list with modifier chords, as in the isolated browser (BrowserRuntime/page_input.py key_events).
const MODIFIERS = {alt: 1, option: 1, ctrl: 2, control: 2, cmd: 4, command: 4, meta: 4, shift: 8};
const NAMED = {
  enter: ['Enter', 'Enter', 13, '\r'], return: ['Enter', 'Enter', 13, '\r'], tab: ['Tab', 'Tab', 9, null],
  escape: ['Escape', 'Escape', 27, null], esc: ['Escape', 'Escape', 27, null], backspace: ['Backspace', 'Backspace', 8, null],
  delete: ['Delete', 'Delete', 46, null], space: [' ', 'Space', 32, ' '],
  arrowup: ['ArrowUp', 'ArrowUp', 38, null], up: ['ArrowUp', 'ArrowUp', 38, null],
  arrowdown: ['ArrowDown', 'ArrowDown', 40, null], down: ['ArrowDown', 'ArrowDown', 40, null],
  arrowleft: ['ArrowLeft', 'ArrowLeft', 37, null], left: ['ArrowLeft', 'ArrowLeft', 37, null],
  arrowright: ['ArrowRight', 'ArrowRight', 39, null], right: ['ArrowRight', 'ArrowRight', 39, null],
  home: ['Home', 'Home', 36, null], end: ['End', 'End', 35, null], pageup: ['PageUp', 'PageUp', 33, null], pagedown: ['PageDown', 'PageDown', 34, null]
};
// macOS editing shortcuts are browser commands, not text; CDP needs them named.
const COMMANDS = {'a:4': 'selectAll', 'c:4': 'copy', 'x:4': 'cut', 'v:4': 'paste', 'z:4': 'undo', 'z:12': 'redo'};
export function keyEvents(combo) {
  if (typeof combo !== 'string' || !combo.length || combo.length > 40) return null;
  const parts = combo.trim().split(/\+(?!$)/).filter(Boolean);
  if (!parts.length) return null;
  const main = parts.pop();
  let modifiers = 0;
  for (const name of parts) {
    const bit = MODIFIERS[name.toLowerCase()];
    if (!bit || modifiers & bit) return null;
    modifiers |= bit;
  }
  let key, code, virtual, text;
  const named = NAMED[main.toLowerCase()];
  if (named) [key, code, virtual, text] = named;
  else if (main.length === 1 && /^[\x21-\x7e]$/.test(main)) {
    key = main; text = main;
    if (/[a-z]/i.test(main)) { code = 'Key' + main.toUpperCase(); virtual = main.toUpperCase().charCodeAt(0); if (modifiers & 8) key = text = main.toUpperCase(); }
    else if (/\d/.test(main)) { code = 'Digit' + main; virtual = main.charCodeAt(0); }
    else { code = ''; virtual = 0; }
  } else return null;
  if (modifiers & 6) text = null; // Ctrl/Cmd combos are shortcuts, never typed characters.
  const down = {type: text ? 'keyDown' : 'rawKeyDown', key, code, windowsVirtualKeyCode: virtual, nativeVirtualKeyCode: virtual, modifiers};
  if (text) Object.assign(down, {text, unmodifiedText: text});
  const command = COMMANDS[`${main.toLowerCase()}:${modifiers}`];
  if (command) down.commands = [command];
  return [down, {type: 'keyUp', key, code, windowsVirtualKeyCode: virtual, nativeVirtualKeyCode: virtual, modifiers}];
}

// Width and height from a base64 JPEG's start-of-frame marker.
export function jpegSize(base64) {
  let bytes;
  try {
    const head = base64.slice(0, 87384);
    bytes = Uint8Array.from(atob(head.slice(0, head.length - head.length % 4)), c => c.charCodeAt(0));
  } catch { return null; }
  if (bytes[0] !== 0xff || bytes[1] !== 0xd8) return null;
  for (let i = 2; i + 9 < bytes.length;) {
    if (bytes[i] !== 0xff) return null;
    const marker = bytes[i + 1];
    const length = (bytes[i + 2] << 8) | bytes[i + 3];
    if (marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker)) {
      return {height: (bytes[i + 5] << 8) | bytes[i + 6], width: (bytes[i + 7] << 8) | bytes[i + 8]};
    }
    i += 2 + length;
  }
  return null;
}

export function validateUpload(p) {
  const ref = p.ref !== undefined;
  const point = p.x !== undefined || p.y !== undefined;
  if (ref && !/^ref_\d{1,9}$/.test(p.ref)) throw fail('invalid_ref');
  if (point && !(Number.isFinite(p.x) && Number.isFinite(p.y))) throw fail('invalid_coordinates');
  if (ref && point) throw fail('use_either_ref_or_coordinates');
  if (!ref && !point) throw fail('ref_or_coordinates_required');
  if (point && p.frameId !== undefined) throw fail('coordinates_are_tab_pixels', 'coordinates_are_tab_pixels: omit frameId with x,y');
  const hasFiles = p.files !== undefined;
  const hasUploadId = p.uploadId !== undefined;
  if (hasFiles === hasUploadId) throw fail('invalid_files');
  if (hasFiles) validateFiles(p.files);
  else if (!identifier(p.uploadId)) throw fail('invalid_files');
}

export function validateFiles(files) {
  if (!Array.isArray(files) || files.length < 1 || files.length > MAX_UPLOAD_FILES) throw fail('invalid_files');
  let bytes = 0;
  for (const file of files) {
    if (!file || !validFileName(file.name) || typeof file.mimeType !== 'string' || file.mimeType.length > 150 ||
        !validBase64(file.base64)) throw fail('invalid_file');
    bytes += base64Bytes(file.base64);
  }
  if (bytes > MAX_INLINE_UPLOAD_BYTES) throw fail('upload_too_large');
}
