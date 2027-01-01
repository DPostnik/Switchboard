import test from 'node:test';
import assert from 'node:assert/strict';
import {webcrypto} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {Controller, HOST, validateFiles, validateInput, validateUpload, keyEvents, jpegSize, websiteURL} from './controller.js';
import {installUpload, installUploadNode, observePage, readComboboxOptions, stageUploadChunk, inspectFocus, domClick, domType, domKey, domScroll, isObscured} from './page.js';
globalThis.crypto ||= webcrypto;
const event = () => ({addListener() {}});
// A minimal JPEG header: SOI and a baseline start-of-frame marker with the given size.
function jpeg(width, height) {
  const bytes = [0xff, 0xd8, 0xff, 0xe0, 0x00, 0x04, 0x00, 0x00, 0xff, 0xc0, 0x00, 0x11, 0x08, height >> 8, height & 255, width >> 8, width & 255, 3, 0, 0, 0, 0];
  return Buffer.from(bytes).toString('base64');
}
// The page function a Runtime.evaluate expression calls, bare or wrapped with the shared helpers, and its argument.
const pageFunction = expression => expression?.match(/(?:^|\nreturn )\((?:async )?function (\w+)/)?.[1];
const pageArgs = expression => JSON.parse(expression.replace(/;\}\)\(\)$/, '').split(')(').at(-1).slice(0, -1));
function mockChrome(stored = {}) {
  const calls = [], tabs = new Map([[10, {id: 10, windowId: 1, url: 'https://example.org/', title: 'Existing'}]]);
  const windows = new Map([[1, {id: 1, type: 'normal', focused: true, incognito: false, state: 'normal'}]]);
  let nextTabId = 20, nextWindowId = 2;
  const chrome = {
    calls, alarmCalls: [], tabsById: tabs, windowsById: windows, page: {}, viewport: {pageX: 0, pageY: 0, clientWidth: 800, clientHeight: 600}, jpeg: jpeg(800, 600),
    storage: {local: {async get() {return structuredClone(stored);}, async set(value) {Object.assign(stored, structuredClone(value));}}},
    runtime: {id: 'testextension', connectNative() {return {onMessage: event(), onDisconnect: event(), postMessage(value) {calls.push(['post', value]);}};}},
    alarms: {async create(name, info) {chrome.alarmCalls.push(['create', name, info]);}, async clear(name) {chrome.alarmCalls.push(['clear', name]);}},
    windows: {
      async getAll(info) {
        calls.push(['windowsGetAll', info]);
        const types = info?.windowTypes;
        return [...windows.values()].filter(w => !types || types.includes(w.type)).map(w => ({...w}));
      },
      async create(value) {
        calls.push(['windowCreate', value]);
        const winId = nextWindowId++;
        const tabId = nextTabId++;
        const tab = {id: tabId, windowId: winId, url: value.url, active: true};
        tabs.set(tabId, tab);
        const win = {id: winId, type: value.type || 'normal', focused: value.focused !== false, incognito: false, state: 'normal', tabs: [{...tab}]};
        windows.set(winId, win);
        return {...win, tabs: [{...tab}]};
      }
    },
    tabs: {
      async update(id, value) {calls.push(['update', id, value]); Object.assign(tabs.get(id), value); return tabs.get(id);},
      async query(filter = {}) {return [...tabs.values()].filter(tab => filter.windowId === undefined || tab.windowId === filter.windowId);},
      async get(id) {assert.ok(tabs.has(id)); return {...tabs.get(id)};},
      async create(value) {calls.push(['create', value]); const id = nextTabId++; const tab = {id, ...value}; tabs.set(id, tab); return tab;},
      async remove(id) {calls.push(['remove', id]); tabs.delete(id);},
      async group(value) {calls.push(['group', value]); return 42;}
    },
    tabGroups: {async query() {return [{id: 42, windowId: 1}];}, async update(id, value) {calls.push(['groupUpdate', id, value]);}},
    debugger: {
      async attach(target) {calls.push(['attach', target]);}, async detach(target) {calls.push(['detach', target]);},
      async sendCommand(target, method, params) {
        calls.push(['cdp', method, params]);
        if (method === 'Page.getFrameTree') return {frameTree: {frame: {id: 'frame1', url: tabs.get(target.tabId).url}}};
        if (method === 'Page.createIsolatedWorld') return {executionContextId: 1};
        if (method === 'Runtime.evaluate') {
          const name = pageFunction(params.expression);
          const base = {url: tabs.get(target.tabId).url, documentToken: 'doc1', x: 30, y: 40};
          const page = chrome.page[name];
          const value = typeof page === 'function' ? page(pageArgs(params.expression), params) : {...base, ...page};
          return value?.__exception ? {exceptionDetails: value.__exception} : {result: {value}};
        }
        if (method === 'Page.getLayoutMetrics') return {cssVisualViewport: {...chrome.viewport}};
        if (method === 'Page.captureScreenshot') return {data: chrome.jpeg};
        if (method === 'DOM.getFrameOwner') return {backendNodeId: 7};
        if (method === 'DOM.getBoxModel') return {model: {content: [100, 200, 500, 200, 500, 500, 100, 500]}};
        if (method === 'DOM.resolveNode') return {object: {objectId: `obj_${params.backendNodeId}_${params.executionContextId}`}};
        if (method === 'Runtime.callFunctionOn') {
          const name = params.functionDeclaration.match(/^function (\w+)/)?.[1];
          const page = chrome.page[name];
          const arg = params.arguments?.[0]?.value;
          const value = typeof page === 'function' ? page(arg, params) : {uploaded: (arg?.files || [1]).length, ...page};
          return value?.__exception ? {exceptionDetails: value.__exception} : {result: {value}};
        }
        return {};
      }
    }
  };
  return chrome;
}
async function paired(chrome = mockChrome(), options) {
  const controller = new Controller(chrome, options); await controller.initialize();
  await controller.welcome({version: 1, profileId: controller.profileId, paired: true, sessionId: 'session1', capability: 'cap1'});
  return controller;
}
function request(controller, operation, params = {}, more = {}) {
  return {type: 'request', id: crypto.randomUUID(), profileId: controller.profileId, chatId: 'chat1',
    sessionId: 'session1', capability: 'cap1', operation, params, ...more};
}
async function select(controller, more = {}) {
  return controller.dispatch(request(controller, 'select', {tabId: 10, userSelected: true}, {leaseId: 'lease1', ...more}));
}
test('authority fails closed before touching Chrome', async () => {
  const controller = await paired();
  for (const bad of [{capability: 'wrong'}, {sessionId: 'old'}, {profileId: 'other'}, {operation: 'Runtime.evaluate'}]) {
    await assert.rejects(controller.dispatch(request(controller, 'list', {}, bad)));
  }
  assert.equal(controller.chrome.calls.length, 0);
});
test('a chat started on the Web can list, open and upload', async () => {
  const controller = await paired();
  const chat = {chatId: 'web:663c4161-5d8d-4f78-8e0a-b5e9d7073e88'};
  assert.ok((await controller.dispatch(request(controller, 'list', {}, chat))).tabs.length > 0);
  await controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'lease2', ...chat}));
  assert.equal(controller.leases.get('lease2').chatId, chat.chatId);
  controller.stageChunk({...request(controller, 'upload', {}, {leaseId: 'lease2', ...chat}), type: 'upload-chunk', uploadId: 'upload1',
    fileIndex: 0, totalFiles: 1, chunkIndex: 0, totalChunks: 1, name: 'a.txt', mimeType: 'text/plain', base64: 'YQ=='});
  await assert.rejects(controller.dispatch(request(controller, 'list', {}, {chatId: 'web 1'})), /invalid_request/);
});
test('explicit handoff and one chat lease protect existing tabs', async () => {
  const controller = await paired();
  await assert.rejects(controller.dispatch(request(controller, 'select', {tabId: 10}, {leaseId: 'lease1'})), /explicit_tab_selection_required/);
  await select(controller);
  await assert.rejects(select(controller, {leaseId: 'lease2', chatId: 'chat2'}), /tab_leased_by_another_chat:chat1/);
  await assert.rejects(controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1', chatId: 'chat2'})), /lease_required/);
  await assert.rejects(controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'lease1'})), /existing_tab_preserved/);
  await controller.stop();
  assert.equal(controller.leases.size, 0);
  assert.ok(controller.chrome.tabsById.has(10));
  assert.ok(!controller.chrome.calls.some(x => ['remove', 'group'].includes(x[0])));
});
test('agent tabs receive groups and only created tabs can close', async () => {
  const controller = await paired();
  const result = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'lease2'}));
  assert.equal(result.tabId, 20);
  assert.ok(controller.chrome.calls.some(x => x[0] === 'group'));
  await controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'lease2'}));
  assert.ok(!controller.chrome.tabsById.has(20));
  assert.ok(controller.chrome.tabsById.has(10));
});
test('privileged URLs and arbitrary native paths never cross browser boundary', async () => {
  for (const value of ['chrome://settings', 'file:///etc/passwd', 'javascript:alert(1)', 'data:text/html,test', 'chrome-extension://id/x']) assert.equal(websiteURL(value), false);
  const controller = await paired();
  await assert.rejects(controller.dispatch(request(controller, 'open', {url: 'file:///tmp/a'}, {leaseId: 'lease2'})));
  assert.equal(controller.chrome.calls.length, 0);
  assert.throws(() => validateFiles([{name: '../secret', mimeType: 'text/plain', base64: 'AA=='}]));
  assert.throws(() => validateFiles([{name: 'a', mimeType: 'text/plain', base64: 'x'.repeat(700004)}]));
  assert.doesNotThrow(() => validateFiles([{name: 'a.txt', mimeType: 'text/plain', base64: 'aGk='}]));
});
test('stale navigation and document references reject before input', async () => {
  const controller = await paired(); await select(controller);
  for (const params of [
    {action: 'click', ref: 'ref_1'},
    {action: 'click', ref: 'ref_1', expectedURL: 'https://wrong.org/', documentToken: 'doc1'},
    {action: 'click', ref: 'ref_1', expectedURL: 'https://example.org/', documentToken: 'oldDoc'}
  ]) await assert.rejects(controller.dispatch(request(controller, 'input', params, {leaseId: 'lease1'})));
  assert.ok(!controller.chrome.calls.some(x => x[0] === 'cdp' && x[1].startsWith('Input.')));
});
test('ambiguous mutation IDs survive worker restart and never replay', async () => {
  const stored = {}; const chrome = mockChrome(stored); const controller = await paired(chrome);
  const action = request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'lease2'});
  chrome.tabs.create = async () => {throw new Error('transport lost after submission');};
  await assert.rejects(controller.dispatch(action));
  assert.equal(stored.journal[action.id].state, 'dispatched');
  const restarted = await paired(mockChrome(stored));
  await assert.rejects(restarted.dispatch({...action, profileId: restarted.profileId}), /outcome_unknown/);
  assert.ok(!restarted.chrome.calls.some(x => x[0] === 'create'));
});
test('stop cancels an in-flight command before further commands', async () => {
  const controller = await paired();
  let resume;
  controller.chrome.debugger.attach = () => new Promise(resolve => {resume = resolve;});
  await select(controller);
  const pending = controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  await new Promise(resolve => setImmediate(resolve));
  const stop = controller.stop();
  resume();
  await stop;
  await assert.rejects(pending, /revoked/);
  assert.ok(!controller.chrome.calls.some(x => x[0] === 'cdp'));
  assert.ok(controller.chrome.calls.some(x => x[0] === 'detach'));
});
test('reconnection grants fresh authority and drops old leases', async () => {
  const controller = await paired(); await select(controller);
  await controller.welcome({version: 1, profileId: controller.profileId, paired: true, sessionId: 'session2', capability: 'cap2'});
  assert.equal(controller.leases.size, 0);
  await assert.rejects(controller.dispatch(request(controller, 'list')), /unauthorized/);
  assert.ok(controller.chrome.tabsById.has(10));
});

test('JavaScript dialog handling uses observed document and never evaluates a blocked page', async () => {
  const controller = await paired(); await select(controller);
  await controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  controller.onDebuggerEvent({tabId: 10}, 'Page.javascriptDialogOpening', {url: 'https://example.org/'});
  controller.chrome.calls.length = 0;
  await controller.dispatch(request(controller, 'input', {action: 'dialog', accept: false, expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  assert.ok(controller.chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.handleJavaScriptDialog'));
  assert.ok(!controller.chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Runtime.evaluate'));
  controller.onDebuggerEvent({tabId: 10}, 'Page.frameNavigated', {frame: {id: 'frame1'}});
  await assert.rejects(controller.dispatch(request(controller, 'input', {action: 'dialog', accept: true, expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'})), /dialog_observation_required/);
});

test('pairing proof persists across worker restarts but never enters status', async () => {
  const stored = {}; const controller = await paired(mockChrome(stored));
  assert.equal(controller.hello().pairingSecret, undefined);
  await controller.welcome({version: 1, profileId: controller.profileId, paired: true, sessionId: 'session2', capability: 'cap2', pairingSecret: 'privateReconnectProof'});
  const restarted = new Controller(mockChrome(stored)); await restarted.initialize();
  assert.equal(restarted.hello().pairingSecret, 'privateReconnectProof');
  assert.equal(restarted.status().pairingSecret, undefined);
});

test('a hung tab close expires, invalidates authority, and never starts queued Chrome work', async () => {
  const stored = {}, chrome = mockChrome(stored);
  const controller = await paired(chrome, {operationTimeoutMs: 30});
  await controller.connect();
  await controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'createdLease'}));
  let finishClose, queries = 0;
  chrome.tabs.remove = () => new Promise(resolve => { finishClose = resolve; });
  chrome.tabs.query = async () => { queries++; return []; };
  const release = request(controller, 'release', {close: true}, {leaseId: 'createdLease'});
  controller.receive(release);
  controller.receive(request(controller, 'list'));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(typeof finishClose, 'function');
  assert.equal(controller.pending, 2);
  assert.equal(controller.status().connected, true);
  assert.equal(queries, 0);
  await controller.queue;
  assert.equal(controller.pending, 0);
  assert.equal(queries, 0);
  assert.equal(controller.session, null);
  assert.equal(controller.leases.size, 0);
  assert.equal(controller.status().connected, false);
  assert.equal(controller.quarantined, true);
  assert.equal(stored.journal[release.id].state, 'dispatched');
  const reply = chrome.calls.find(x => x[0] === 'post' && x[1].id === release.id)?.[1];
  assert.equal(reply.error.code, 'operation_timeout_unknown_outcome');
  await controller.connect();
  assert.equal(controller.port, null);
  await assert.rejects(controller.welcome({version: 1, profileId: controller.profileId, paired: true, sessionId: 'new', capability: 'new'}), /previous_operation_still_pending/);
  finishClose();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(controller.quarantined, false);
  assert.equal(controller.session, null);
  assert.equal(stored.journal[release.id].state, 'dispatched');
  assert.equal(queries, 0);
});

test('a late Chrome response cannot continue input after its deadline', async () => {
  const controller = await paired(mockChrome(), {operationTimeoutMs: 10});
  let finishAttach;
  controller.chrome.debugger.attach = () => new Promise(resolve => { finishAttach = resolve; });
  await select(controller);
  await assert.rejects(controller.boundedDispatch(request(controller, 'input', {
    action: 'click', ref: 'ref_1', expectedURL: 'https://example.org/', documentToken: 'doc1'
  }, {leaseId: 'lease1'})), /operation_timeout_unknown_outcome/);
  assert.equal(controller.quarantined, true);
  finishAttach();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(controller.quarantined, false);
  assert.equal(controller.session, null);
  assert.ok(!controller.chrome.calls.some(x => x[0] === 'cdp'));
});

test('closing an unowned tab and internal detach callbacks preserve other leases', async () => {
  const controller = await paired();
  await controller.connect();
  await select(controller);
  const generation = controller.generation;
  await controller.detach(999);
  assert.equal(controller.generation, generation);
  assert.equal(controller.leases.size, 1);
  assert.ok(!controller.chrome.calls.some(x => x[0] === 'post' && x[1].event === 'detached'));
  await controller.detach(10);
  assert.equal(controller.leases.size, 0);
  const afterOwned = controller.generation;
  await controller.detach(10);
  assert.equal(controller.generation, afterOwned);
  assert.equal(controller.chrome.calls.filter(x => x[0] === 'post' && x[1].event === 'detached').length, 1);
});

test('another tab closing or another chat being revoked does not cancel in-flight work', async () => {
  const controller = await paired();
  await controller.connect();
  let resume;
  const attach = controller.chrome.debugger.attach;
  controller.chrome.debugger.attach = target => target.tabId === 10
    ? new Promise(resolve => { resume = resolve; })
    : attach(target);
  await select(controller);
  await controller.dispatch(request(controller, 'open', {url: 'https://example.org/other'}, {leaseId: 'lease2', chatId: 'chat2'}));
  const pending = controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  await new Promise(resolve => setImmediate(resolve));
  await controller.detach(20);
  await controller.revoke('chat2');
  resume();
  const result = await pending;
  assert.equal(result.url, 'https://example.org/');
  assert.equal(controller.leases.size, 1);
});

test('revoking a chat or its tab cancels only that work', async () => {
  const controller = await paired();
  await controller.connect();
  let resume;
  controller.chrome.debugger.attach = () => new Promise(resolve => {resume = resolve;});
  await select(controller);
  const read = controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  await new Promise(resolve => setImmediate(resolve));
  const detach = controller.detach(10);
  resume();
  await detach;
  await assert.rejects(read, /revoked/);
  let finishCreate;
  controller.chrome.tabs.create = value => new Promise(resolve => { finishCreate = () => resolve({id: 20, ...value}); });
  const open = controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'lease3'}));
  await new Promise(resolve => setImmediate(resolve));
  await controller.revoke('chat1');
  finishCreate();
  await assert.rejects(open, /revoked/);
  assert.equal(controller.leases.size, 0);
  await controller.dispatch(request(controller, 'list', {}, {chatId: 'chat2'}));
});

test('opening after the last owned tab closes creates a fresh group without retry', async () => {
  const chrome = mockChrome(), groups = new Set();
  let nextGroup = 100;
  chrome.tabGroups.query = async () => [...groups].map(id => ({id}));
  chrome.tabs.group = async value => {
    chrome.calls.push(['group', value]);
    if (value.groupId !== undefined && !groups.has(value.groupId)) throw new Error('No group with id');
    const id = value.groupId ?? nextGroup++;
    groups.add(id);
    for (const tabId of value.tabIds) chrome.tabsById.get(tabId).groupId = id;
    return id;
  };
  chrome.tabs.remove = async id => {
    chrome.calls.push(['remove', id]);
    const groupId = chrome.tabsById.get(id)?.groupId;
    chrome.tabsById.delete(id);
    if (![...chrome.tabsById.values()].some(tab => tab.groupId === groupId)) groups.delete(groupId);
  };
  const controller = await paired(chrome);
  await controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'first'}));
  const firstGroup = controller.groups.get('chat1');
  await controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'first'}));
  assert.equal(groups.has(firstGroup), false);
  const second = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'second'}));
  assert.equal(second.created, true);
  assert.notEqual(controller.groups.get('chat1'), firstGroup);
  assert.equal(chrome.calls.filter(call => call[0] === 'create').length, 2);
  const groupCalls = chrome.calls.filter(call => call[0] === 'group');
  assert.equal(groupCalls.length, 2);
  assert.equal(groupCalls[1][1].groupId, undefined);
  assert.ok(chrome.tabsById.has(10));
});

test('failed group observation never creates a tab or retries a mutation', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome);
  controller.groups.set('chat1', 42);
  let queries = 0;
  chrome.tabGroups.query = async () => {queries++; throw new Error('group observation failed');};
  await assert.rejects(controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'failed'})), /group observation failed/);
  assert.equal(queries, 1);
  assert.ok(!chrome.calls.some(call => call[0] === 'create' || call[0] === 'group'));
  assert.equal(controller.groups.get('chat1'), 42);
  assert.ok(chrome.tabsById.has(10));
});


test('an observed existing group is reused on the first grouping attempt', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome);
  controller.groups.set('chat1', 42);
  await controller.dispatch(request(controller, 'open', {url: 'https://example.org/'}, {leaseId: 'new'}));
  const groups = chrome.calls.filter(call => call[0] === 'group');
  assert.equal(groups.length, 1);
  assert.equal(groups[0][1].groupId, 42);
  assert.equal(chrome.calls.filter(call => call[0] === 'create').length, 1);
});

test('open targets a normal window when a PWA window is focused alongside a normal window', async () => {
  const chrome = mockChrome();
  chrome.windowsById.clear();
  chrome.windowsById.set(1, {id: 1, type: 'app', focused: true, incognito: false, state: 'normal'});
  chrome.windowsById.set(2, {id: 2, type: 'normal', focused: false, incognito: false, state: 'normal'});
  const group = chrome.tabs.group;
  chrome.tabs.group = async value => {
    for (const tabId of value.tabIds) {
      const win = chrome.windowsById.get(chrome.tabsById.get(tabId)?.windowId);
      if (win?.type !== 'normal') throw new Error('Grouping is not supported by tabs in this window.');
    }
    return group(value);
  };
  const controller = await paired(chrome);
  const result = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/pwa-alongside'}, {leaseId: 'lease-pwa-1'}));
  assert.equal(result.created, true);
  assert.equal(chrome.tabsById.get(result.tabId).windowId, 2);
  assert.equal(chrome.calls.find(call => call[0] === 'create')[1].windowId, 2);
  assert.equal(chrome.calls.some(call => call[0] === 'windowCreate'), false);
  assert.equal(controller.leases.get('lease-pwa-1')?.tabId, result.tabId);
});

test('open creates a background normal window when only a PWA window is open', async () => {
  const chrome = mockChrome();
  chrome.windowsById.clear();
  chrome.windowsById.set(1, {id: 1, type: 'app', focused: true, incognito: false, state: 'normal'});
  const group = chrome.tabs.group;
  chrome.tabs.group = async value => {
    for (const tabId of value.tabIds) {
      const win = chrome.windowsById.get(chrome.tabsById.get(tabId)?.windowId);
      if (win?.type !== 'normal') throw new Error('Grouping is not supported by tabs in this window.');
    }
    return group(value);
  };
  const controller = await paired(chrome);
  const result = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/pwa-only'}, {leaseId: 'lease-pwa-2'}));
  assert.equal(result.created, true);
  assert.equal(chrome.calls.some(call => call[0] === 'create'), false);
  const windowCreate = chrome.calls.find(call => call[0] === 'windowCreate');
  assert.deepEqual(windowCreate[1], {url: 'https://example.org/pwa-only', type: 'normal', focused: false});
  const createdTab = chrome.tabsById.get(result.tabId);
  assert.equal(chrome.windowsById.get(createdTab.windowId)?.type, 'normal');
  assert.equal(chrome.windowsById.get(createdTab.windowId)?.focused, false);
  assert.equal(controller.leases.get('lease-pwa-2')?.tabId, result.tabId);
});

test('open prefers the chat group normal window and otherwise the focused normal window', async () => {
  const chrome = mockChrome();
  chrome.windowsById.clear();
  chrome.windowsById.set(1, {id: 1, type: 'normal', focused: false, incognito: false, state: 'normal'});
  chrome.windowsById.set(2, {id: 2, type: 'normal', focused: true, incognito: false, state: 'normal'});
  const controller = await paired(chrome);
  const first = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/focused'}, {leaseId: 'lease-norm-1'}));
  assert.equal(chrome.tabsById.get(first.tabId).windowId, 2);
  chrome.tabGroups.query = async () => [{id: 42, windowId: 1}];
  const second = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/grouped'}, {leaseId: 'lease-norm-2'}));
  assert.equal(chrome.tabsById.get(second.tabId).windowId, 1);
});

test('failed tab grouping closes the newly created tab so no orphan unleased tab remains', async () => {
  const chrome = mockChrome();
  chrome.tabs.group = async () => { throw new Error('Grouping is not supported by tabs in this window.'); };
  const controller = await paired(chrome);
  await assert.rejects(
    controller.dispatch(request(controller, 'open', {url: 'https://example.org/fail-group'}, {leaseId: 'lease-fail-1'})),
    error => error.code === 'tab_group_failed' && /Grouping is not supported/.test(error.message)
  );
  assert.equal(controller.leases.size, 0);
  assert.deepEqual([...chrome.tabsById.keys()], [10]);
  assert.ok(chrome.calls.some(call => call[0] === 'remove' && call[1] === 20));

  chrome.tabs.group = async () => 42;
  chrome.tabGroups.update = async () => { throw new Error('Group update rejected'); };
  await assert.rejects(
    controller.dispatch(request(controller, 'open', {url: 'https://example.org/fail-update'}, {leaseId: 'lease-fail-2'})),
    error => error.code === 'tab_group_failed' && /Group update rejected/.test(error.message)
  );
  assert.equal(controller.leases.size, 0);
  assert.deepEqual([...chrome.tabsById.keys()], [10]);
  assert.ok(chrome.calls.some(call => call[0] === 'remove' && call[1] === 21));
});

test('background typing validates ref and inserts text via isolated-world domType with userGesture', async () => {
  const controller = await paired(); await select(controller);
  let resolved = false, typed = false;
  const original = controller.chrome.debugger.sendCommand;
  controller.chrome.debugger.sendCommand = async (target, method, params) => {
    if (method === 'Runtime.evaluate' && pageFunction(params.expression) === 'resolveElement') resolved = true;
    if (method === 'Runtime.evaluate' && pageFunction(params.expression) === 'domType') {
      assert.equal(resolved, true);
      assert.equal(params.userGesture, true);
      typed = true;
    }
    return original(target, method, params);
  };
  await controller.dispatch(request(controller, 'input', {action: 'type', ref: 'ref_1', text: 'hello', expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  assert.equal(typed, true);
  assert.equal(controller.chrome.calls.some(c => c[0] === 'update'), false);
});

test('dialog-opening input yields the queue without replay or transport quarantine', async () => {
  const controller = await paired(undefined, {operationTimeoutMs: 100}); await select(controller);
  await controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  let finish, clicks = 0;
  const original = controller.chrome.debugger.sendCommand;
  controller.chrome.debugger.sendCommand = async (target, method, params) => {
    if (method === 'Runtime.evaluate' && pageFunction(params.expression) === 'domClick') {
      clicks++;
      const waiting = new Promise(resolve => { finish = resolve; });
      controller.onDebuggerEvent(target, 'Page.javascriptDialogOpening', {url: 'https://example.org/'});
      return waiting;
    }
    if (method === 'Page.handleJavaScriptDialog') { finish({result: {value: {}}}); }
    return original(target, method, params);
  };
  const replies = [];
  controller.port = {postMessage: message => replies.push(message)};
  controller.receive(request(controller, 'input', {action: 'click', ref: 'ref_1', expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  await controller.queue;
  assert.equal(replies[0].result.dialogPending, true);
  controller.receive(request(controller, 'input', {action: 'dialog', accept: true, expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  await controller.queue;
  assert.equal(replies[1].result.handled, true);
  assert.equal(clicks, 1);
  assert.equal(controller.quarantined, false);
  assert.equal(controller.dialogWaiters.size, 0);
});


test('input and reads stay completely in the background without activating the leased tab', async () => {
  const controller = await paired(); await select(controller);
  await controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  await controller.dispatch(request(controller, 'input', {action: 'click', ref: 'ref_1', expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  await controller.dispatch(request(controller, 'input', {action: 'type', ref: 'ref_1', text: 'abc', expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  await controller.dispatch(request(controller, 'input', {action: 'key', ref: 'ref_1', key: 'Enter', expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  await controller.dispatch(request(controller, 'input', {action: 'scroll', deltaY: 200, expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  await controller.dispatch(request(controller, 'input', {action: 'batch', steps: [{action: 'click', ref: 'ref_1'}], expectedURL: 'https://example.org/', documentToken: 'doc1'}, {leaseId: 'lease1'}));
  assert.equal(controller.chrome.calls.some(c => c[0] === 'update'), false);
  assert.equal(controller.chrome.calls.some(c => c[0] === 'cdp' && c[1].startsWith('Input.')), false);
});

test('rename publishes Unicode metadata without reconnecting or revoking leases', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome);
  await controller.connect();
  await select(controller);
  const session = controller.session;
  const port = controller.port;
  await controller.rename(' Даниил Посник ');
  assert.equal(controller.status().profileName, 'Даниил Посник');
  assert.equal((await chrome.storage.local.get()).profileName, 'Даниил Посник');
  assert.deepEqual(chrome.calls.filter(call => call[0] === 'post').at(-1), ['post', {type: 'event', event: 'profileRenamed', profileName: 'Даниил Посник'}]);
  assert.equal(controller.port, port);
  assert.equal(controller.session, session);
  assert.equal(controller.leases.size, 1);
});

const observed = {expectedURL: 'https://example.org/', documentToken: 'doc1'};
const inputs = calls => calls.filter(c => c[0] === 'cdp' && c[1].startsWith('Input.')).map(c => c[2]);
const domInputs = calls => calls
  .filter(c => c[0] === 'cdp' && c[1] === 'Runtime.evaluate' && /^(domClick|domType|domKey|domScroll)$/.test(pageFunction(c[2].expression)))
  .map(c => ({
    fn: pageFunction(c[2].expression),
    args: pageArgs(c[2].expression),
    userGesture: c[2].userGesture === true,
    contextId: c[2].contextId
  }));
async function shot(controller) {
  return controller.dispatch(request(controller, 'screenshot', {}, {leaseId: 'lease1'}));
}

test('input arguments are validated before Chrome is touched', () => {
  for (const bad of [
    {action: 'click'}, {action: 'click', ref: 'ref_1', x: 1, y: 2}, {action: 'click', x: 1}, {action: 'click', ref: 'button'},
    {action: 'hover', x: 1, y: 2}, {action: 'type', text: ''}, {action: 'type', text: 'a', x: 1, y: 2},
    {action: 'key', key: 'F13'}, {action: 'key', key: 'cmd+cmd+a'}, {action: 'key', key: 'Enter;rm'},
    {action: 'scroll', deltaY: 0}, {action: 'scroll', deltaY: 9000}, {action: 'scroll_to'},
    {action: 'set_value', ref: 'ref_1'}, {action: 'set_value', ref: 'ref_1', value: 'a', checked: true}
  ]) assert.throws(() => validateInput(bad), undefined, JSON.stringify(bad));
  for (const good of [
    {action: 'click', ref: 'ref_1'}, {action: 'click', x: 10, y: 20}, {action: 'triple_click', x: 0, y: 0},
    {action: 'type', text: 'hi'}, {action: 'key', key: 'shift+Tab'}, {action: 'key', key: 'cmd+a'},
    {action: 'scroll', deltaY: 300}, {action: 'scroll', x: 5, y: 5, deltaY: -300}, {action: 'set_value', ref: 'ref_2', checked: false}
  ]) assert.doesNotThrow(() => validateInput(good), JSON.stringify(good));
});

test('key chords follow the closed list with CDP modifiers and editing commands', () => {
  const [down, up] = keyEvents('cmd+a');
  assert.equal(down.type, 'rawKeyDown');
  assert.equal(down.modifiers, 4);
  assert.deepEqual(down.commands, ['selectAll']);
  assert.equal(up.type, 'keyUp');
  assert.equal(keyEvents('shift+Tab')[0].modifiers, 8);
  assert.equal(keyEvents('Enter')[0].text, '\r');
  assert.equal(keyEvents('shift+a')[0].text, 'A');
  assert.equal(keyEvents('ctrl+c')[0].text, undefined);
  assert.equal(keyEvents('F5'), null);
});

test('screenshot reports its pixel size, document and viewport; JPEG size is read from the image', async () => {
  assert.deepEqual(jpegSize(jpeg(1280, 720)), {width: 1280, height: 720});
  assert.equal(jpegSize('AA=='), null);
  const controller = await paired(); await select(controller);
  controller.chrome.page.pageInfo = {devicePixelRatio: 2};
  controller.chrome.viewport = {pageX: 0, pageY: 0, clientWidth: 1600, clientHeight: 1000};
  controller.chrome.jpeg = jpeg(1280, 800);
  const result = await shot(controller);
  assert.equal(result.width, 1280);
  assert.equal(result.height, 800);
  assert.equal(result.documentToken, 'doc1');
  assert.deepEqual(result.viewport, {width: 1600, height: 1000});
  const capture = controller.chrome.calls.find(c => c[1] === 'Page.captureScreenshot')[2];
  assert.equal(capture.clip.scale, 1280 / (1600 * 2));
});

test('coordinate click maps screenshot pixels to CSS pixels and needs a current screenshot', async () => {
  const controller = await paired(); await select(controller);
  const click = {action: 'click', x: 640, y: 400, ...observed};
  await assert.rejects(controller.dispatch(request(controller, 'input', click, {leaseId: 'lease1'})), /screenshot_required/);
  controller.chrome.viewport = {pageX: 0, pageY: 0, clientWidth: 1600, clientHeight: 1000};
  controller.chrome.jpeg = jpeg(1280, 800);
  await shot(controller);
  controller.chrome.calls.length = 0;
  const result = await controller.dispatch(request(controller, 'input', click, {leaseId: 'lease1'}));
  assert.equal(result.performed, 'click');
  const events = domInputs(controller.chrome.calls);
  assert.equal(events.length, 1);
  assert.equal(events[0].fn, 'domClick');
  assert.equal(events[0].userGesture, true);
  assert.equal(events[0].args.x, 800);
  assert.equal(events[0].args.y, 500);
  // Scrolling moves what lies under the pixels: the old screenshot no longer maps.
  controller.chrome.viewport = {...controller.chrome.viewport, pageY: 300};
  controller.chrome.calls.length = 0;
  await assert.rejects(controller.dispatch(request(controller, 'input', click, {leaseId: 'lease1'})), /screenshot_stale/);
  await assert.rejects(controller.dispatch(request(controller, 'input', {...click, y: 900}, {leaseId: 'lease1'})), /screenshot_stale|coordinates_outside/);
  assert.equal(domInputs(controller.chrome.calls).length, 0);
});

test('coordinate click refuses sensitive fields and file inputs under the point', async () => {
  const controller = await paired(); await select(controller);
  await shot(controller);
  controller.chrome.calls.length = 0;
  for (const [page, error] of [[{found: true, sensitive: true}, /sensitive_input/], [{found: true, file: true}, /file_input_use_upload/]]) {
    controller.chrome.page.inspectPoint = page;
    await assert.rejects(controller.dispatch(request(controller, 'input', {action: 'click', x: 10, y: 10, ...observed}, {leaseId: 'lease1'})), error);
  }
  assert.equal(domInputs(controller.chrome.calls).length, 0);
});

test('double, triple and right clicks pass counted presses to domClick', async () => {
  const controller = await paired(); await select(controller);
  for (const [action, button, count] of [['double_click', 'left', 2], ['triple_click', 'left', 3], ['right_click', 'right', 1]]) {
    controller.chrome.calls.length = 0;
    await controller.dispatch(request(controller, 'input', {action, ref: 'ref_1', ...observed}, {leaseId: 'lease1'}));
    const clicks = domInputs(controller.chrome.calls);
    assert.equal(clicks.length, 1);
    assert.equal(clicks[0].fn, 'domClick');
    assert.equal(clicks[0].args.button, button);
    assert.equal(clicks[0].args.count, count);
  }
});

test('typing without a ref goes to a verified, non-sensitive focused field', async () => {
  const controller = await paired(); await select(controller);
  const type = {action: 'type', text: 'hello', ...observed};
  controller.chrome.page.inspectFocus = {focused: true, crossFrame: false, sensitive: true, editable: true};
  await assert.rejects(controller.dispatch(request(controller, 'input', type, {leaseId: 'lease1'})), /sensitive_input/);
  controller.chrome.page.inspectFocus = {focused: false};
  await assert.rejects(controller.dispatch(request(controller, 'input', type, {leaseId: 'lease1'})), /no_focused_element/);
  controller.chrome.page.inspectFocus = {focused: true, crossFrame: true};
  await assert.rejects(controller.dispatch(request(controller, 'input', type, {leaseId: 'lease1'})), /focused_element_unverified/);
  assert.equal(domInputs(controller.chrome.calls).length, 0);
  controller.chrome.page.inspectFocus = {focused: true, crossFrame: false, sensitive: false, editable: true};
  await controller.dispatch(request(controller, 'input', type, {leaseId: 'lease1'}));
  assert.deepEqual(domInputs(controller.chrome.calls), [{fn: 'domType', args: {text: 'hello'}, userGesture: true, contextId: 1}]);
});

test('scroll goes to a point or the viewport centre, never a fixed corner', async () => {
  const controller = await paired(); await select(controller);
  await controller.dispatch(request(controller, 'input', {action: 'scroll', deltaY: 300, ...observed}, {leaseId: 'lease1'}));
  const scrolls = domInputs(controller.chrome.calls);
  assert.equal(scrolls.length, 1);
  assert.equal(scrolls[0].fn, 'domScroll');
  assert.deepEqual([scrolls[0].args.x, scrolls[0].args.y, scrolls[0].args.deltaY], [400, 300, 300]);
});

test('input by ref inside a frame executes in that frame isolated world', async () => {
  const controller = await paired(); await select(controller);
  const original = controller.chrome.debugger.sendCommand;
  controller.chrome.debugger.sendCommand = async (target, method, params) => {
    if (method === 'Page.getFrameTree') {
      return {frameTree: {frame: {id: 'frame1', url: 'https://example.org/'}, childFrames: [{frame: {id: 'child', url: 'https://forms.example.org/'}}]}};
    }
    if (method === 'Page.createIsolatedWorld' && params.frameId === 'child') return {executionContextId: 2};
    return original(target, method, params);
  };
  await controller.dispatch(request(controller, 'input', {action: 'click', ref: 'ref_1', frameId: 'child', ...observed}, {leaseId: 'lease1'}));
  const clicks = domInputs(controller.chrome.calls);
  assert.equal(clicks.length, 1);
  assert.equal(clicks[0].fn, 'domClick');
  assert.equal(clicks[0].contextId, 2);
  assert.equal(clicks[0].args.ref, 'ref_1');
  await assert.rejects(controller.dispatch(request(controller, 'input', {action: 'click', x: 1, y: 1, frameId: 'child', ...observed}, {leaseId: 'lease1'})), /coordinates_are_tab_pixels/);
});

test('set_value clicks a checkbox only when its state differs and selects options by label', async () => {
  const controller = await paired(); await select(controller);
  controller.chrome.page.resolveElement = {checked: true, type: 'checkbox'};
  const same = await controller.dispatch(request(controller, 'input', {action: 'set_value', ref: 'ref_1', checked: true, ...observed}, {leaseId: 'lease1'}));
  assert.equal(same.unchanged, true);
  assert.equal(domInputs(controller.chrome.calls).length, 0);
  await controller.dispatch(request(controller, 'input', {action: 'set_value', ref: 'ref_1', checked: false, ...observed}, {leaseId: 'lease1'}));
  assert.equal(domInputs(controller.chrome.calls).filter(e => e.fn === 'domClick').length, 1);
  controller.chrome.page.resolveElement = {checked: true, type: 'radio'};
  await assert.rejects(controller.dispatch(request(controller, 'input', {action: 'set_value', ref: 'ref_1', checked: false, ...observed}, {leaseId: 'lease1'})), /radio_cannot_be_unchecked/);
  controller.chrome.page.selectOption = {selected: 'Poland'};
  const chosen = await controller.dispatch(request(controller, 'input', {action: 'set_value', ref: 'ref_3', value: 'Poland', ...observed}, {leaseId: 'lease1'}));
  assert.equal(chosen.selected, 'Poland');
});

test('a zoomed screenshot keeps the full screenshot mapping', async () => {
  const controller = await paired(); await select(controller);
  controller.chrome.viewport = {pageX: 0, pageY: 0, clientWidth: 1600, clientHeight: 1000};
  controller.chrome.jpeg = jpeg(1280, 800);
  await shot(controller);
  const zoom = await controller.dispatch(request(controller, 'screenshot', {clip: {x: 100, y: 100, width: 200, height: 100}}, {leaseId: 'lease1'}));
  assert.deepEqual(zoom.zoom, {x: 100, y: 100, width: 200, height: 100});
  const capture = controller.chrome.calls.filter(c => c[1] === 'Page.captureScreenshot').at(-1)[2];
  assert.deepEqual([capture.clip.x, capture.clip.y, capture.clip.width, capture.clip.height], [125, 125, 250, 125]);
  assert.equal(controller.shots.get(10).imageWidth, 1280);
  await assert.rejects(controller.dispatch(request(controller, 'screenshot', {clip: {x: 1200, y: 0, width: 200, height: 10}}, {leaseId: 'lease1'})), /clip_outside_screenshot/);
  await assert.rejects(controller.dispatch(request(controller, 'screenshot', {waitSeconds: 60}, {leaseId: 'lease1'})), /invalid_wait_seconds/);
});

test('re-selecting the same chat’s managed tab reuses its original lease', async () => {
  const controller = await paired();
  const first = await select(controller);
  const resumed = await controller.dispatch(request(controller, 'select', {tabId: 10}, {leaseId: 'lease1'}));
  assert.equal(resumed.resumed, true);
  assert.equal(resumed.leaseId, first.leaseId);
  assert.equal(controller.leases.size, 1);
  assert.equal(controller.chrome.calls.filter(call => call[0] === 'attach').length, 1);
  await controller.stop();
});

test('selected tabs render idle, active, pointer, and navigation states in the leased document', async () => {
  const chrome = mockChrome();
  const overlays = [];
  chrome.i18n = {getMessage: key => ({tabOverlayIdle: 'Switchboard · Tab connected', tabOverlayActive: 'Switchboard · Agent working'})[key]};
  chrome.page.renderTabOverlay = args => overlays.push(args);
  const controller = await paired(chrome);
  const settle = () => new Promise(resolve => setImmediate(resolve));
  await select(controller);
  await settle();
  assert.deepEqual(overlays.at(-1), {active: false, label: 'Switchboard · Tab connected'});
  await controller.dispatch(request(controller, 'input', {action: 'click', ref: 'ref_1', ...observed}, {leaseId: 'lease1'}));
  await settle();
  assert.ok(overlays.some(overlay => overlay.active && overlay.label === 'Switchboard · Agent working'));
  const pointer = overlays.at(-1).point;
  assert.equal(pointer.documentToken, observed.documentToken);
  assert.deepEqual({x: pointer.x, y: pointer.y}, {x: 30, y: 40});
  controller.onDebuggerEvent({tabId: 10}, 'Page.frameNavigated', {frame: {id: 'frame2'}});
  await settle();
  assert.deepEqual(overlays.at(-1), {active: false, label: 'Switchboard · Tab connected'});
  await controller.stop();
  assert.deepEqual(overlays.at(-1), {remove: true});
});

test('app release removes only the named indicator and keeps the existing page open', async () => {
  const controller = await paired();
  await controller.connect();
  await select(controller);
  await controller.dispatch(request(controller, 'open', {url: 'https://example.org/other'}, {leaseId: 'lease2', chatId: 'chat2'}));
  await new Promise(resolve => setImmediate(resolve));
  const {calls} = controller.chrome;
  calls.length = 0;
  const release = request(controller, 'release', {}, {leaseId: 'lease1', type: 'release-lease'});
  await controller.releaseFromApp(release);
  assert.deepEqual(calls.at(-1), ['post', {type: 'response', id: release.id, result: {released: true, closed: false}}]);
  assert.match(calls[0][2].expression, /\{"remove":true\}\)$/);
  assert.deepEqual(calls[1], ['detach', {tabId: 10}]);
  assert.equal(controller.chrome.tabsById.has(10), true);
  assert.deepEqual([...controller.leases.keys()], ['lease2']);
  await controller.stop();
});


test('popup releases an exact lease by title and keeps another lease in the same chat', async () => {
  const controller = await paired();
  await controller.connect();
  await select(controller);
  await controller.dispatch(request(controller, 'open', {url: 'https://example.org/other'}, {leaseId: 'lease2'}));
  assert.equal(controller.status().leases.find(lease => lease.leaseId === 'lease1').title, 'Existing');
  controller.titleChanged(10, 'Form in progress');
  assert.equal(controller.status().leases.find(lease => lease.leaseId === 'lease1').title, 'Form in progress');

  const session = controller.session;
  const status = await controller.releaseFromPopup('lease1');
  assert.deepEqual(status.leases.map(lease => lease.leaseId), ['lease2']);
  assert.equal(controller.session, session);
  assert.equal(controller.chrome.tabsById.has(10), true);
  assert.ok(!controller.chrome.calls.some(call => call[0] === 'update' || call[0] === 'remove'));
  assert.deepEqual(controller.chrome.calls.filter(call => call[0] === 'post').at(-1), ['post', {
    type: 'event', event: 'detached', profileId: controller.profileId, tabId: 10, leaseId: 'lease1'
  }]);

  // A stale button cannot address a new lease for the same tab.
  await select(controller, {leaseId: 'lease3'});
  const reopened = await controller.releaseFromPopup('lease1');
  assert.deepEqual(reopened.leases.map(lease => lease.leaseId), ['lease2', 'lease3']);
  await controller.stop();
});

test('upload validates ref/coordinates and files/uploadId before touching Chrome', async () => {
  const file = [{name: 'cv.pdf', mimeType: 'application/pdf', base64: 'JVBERi0x'}];
  for (const bad of [
    {files: file},
    {ref: 'ref_1', x: 10, y: 20, files: file},
    {ref: 'bad_ref', files: file},
    {x: 10, y: 20, frameId: 'child', files: file},
    {ref: 'ref_1'},
    {ref: 'ref_1', files: file, uploadId: 'up1'},
    {ref: 'ref_1', uploadId: 'bad id!'}
  ]) assert.throws(() => validateUpload(bad));
  assert.doesNotThrow(() => validateUpload({ref: 'ref_1', files: file}));
  assert.doesNotThrow(() => validateUpload({x: 10, y: 20, uploadId: 'up_1'}));
});

test('upload injects directly when ref resolves to a file input or its label', async () => {
  const controller = await paired(); await select(controller);
  const file = [{name: 'cv.pdf', mimeType: 'application/pdf', base64: 'JVBERi0x'}];
  controller.chrome.page.resolveFileInput = {direct: true, ref: 'ref_9', multiple: false};
  let installed = null;
  controller.chrome.page.installUpload = args => { installed = args; return {uploaded: args.files.length, names: ['cv.pdf']}; };
  const result = await controller.dispatch(request(controller, 'upload', {ref: 'ref_2', files: file, ...observed}, {leaseId: 'lease1'}));
  assert.equal(result.method, 'direct');
  assert.equal(result.uploaded, 1);
  assert.deepEqual(result.names, ['cv.pdf']);
  assert.equal(installed.ref, 'ref_9');
  assert.ok(!controller.chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.setInterceptFileChooserDialog'));
  // Single-file input rejects two files before modifying the page.
  await assert.rejects(controller.dispatch(request(controller, 'upload', {ref: 'ref_2', files: [...file, ...file], ...observed}, {leaseId: 'lease1'})), /single_file_required/);
});

test('upload intercepts the file chooser when targeting an upload button or screenshot coordinates', async () => {
  const controller = await paired(mockChrome(), {fileChooserTimeoutMs: 100});
  await select(controller);
  const file = [{name: 'resume.pdf', mimeType: 'application/pdf', base64: 'JVBERi0x'}];
  controller.chrome.page.resolveFileInput = {direct: false};
  let calledNode = null;
  controller.chrome.page.installUploadNode = (args, params) => {
    calledNode = {args, objectId: params.objectId};
    return {uploaded: args.files.length, names: ['resume.pdf']};
  };
  const send = controller.chrome.debugger.sendCommand.bind(controller.chrome.debugger);
  controller.chrome.debugger.sendCommand = async (target, method, params) => {
    const out = await send(target, method, params);
    if (method === 'Runtime.evaluate' && pageFunction(params.expression) === 'domClick') {
      queueMicrotask(() => controller.onDebuggerEvent({tabId: target.tabId}, 'Page.fileChooserOpened', {
        frameId: 'frame1', mode: 'selectSingle', backendNodeId: 91
      }));
    }
    return out;
  };
  const result = await controller.dispatch(request(controller, 'upload', {ref: 'ref_5', files: file, ...observed}, {leaseId: 'lease1'}));
  assert.equal(result.method, 'chooser');
  assert.equal(result.uploaded, 1);
  assert.equal(calledNode.objectId, 'obj_91_1');
  const cdp = controller.chrome.calls.filter(x => x[0] === 'cdp').map(x => [x[1], x[2]]);
  const intercept = cdp.filter(([m]) => m === 'Page.setInterceptFileChooserDialog').map(([, p]) => p.enabled);
  assert.deepEqual(intercept, [true, false]);
  assert.ok(cdp.some(([m]) => m === 'DOM.enable'));
  assert.ok(cdp.some(([m, p]) => m === 'DOM.resolveNode' && p.backendNodeId === 91 && p.executionContextId === 1));
  assert.ok(cdp.some(([m, p]) => m === 'Runtime.releaseObject' && p.objectId === 'obj_91_1'));

  // Coordinate upload classifies the point (allowing file inputs, blocking sensitive fields) and uses chooser interception.
  await shot(controller);
  controller.chrome.page.inspectPoint = {found: true, sensitive: true, file: false};
  await assert.rejects(controller.dispatch(request(controller, 'upload', {x: 100, y: 100, files: file, ...observed}, {leaseId: 'lease1'})), /sensitive_input/);
  controller.chrome.page.inspectPoint = {found: true, sensitive: false, file: true};
  const byCoords = await controller.dispatch(request(controller, 'upload', {x: 100, y: 100, files: file, ...observed}, {leaseId: 'lease1'}));
  assert.equal(byCoords.method, 'chooser');
});

test('upload without a file chooser attaches the files to the input the page clicked', async () => {
  const controller = await paired(mockChrome(), {fileChooserTimeoutMs: 25});
  await select(controller);
  const file = [{name: 'notes.md', mimeType: 'text/markdown', base64: 'IyBI'}];
  const order = [];
  let installed = null;
  controller.chrome.page.watchFileInput = () => { order.push('watch'); return {watching: true}; };
  controller.chrome.page.domClick = () => { order.push('click'); return {}; };
  controller.chrome.page.resolveFileInput = args => args.clicked ? {direct: true, ref: 'ref_77', multiple: false} : {direct: false};
  controller.chrome.page.installUpload = args => { installed = args; return {uploaded: 1, names: ['notes.md']}; };
  const result = await controller.dispatch(request(controller, 'upload', {ref: 'ref_5', files: file, ...observed}, {leaseId: 'lease1'}));
  assert.equal(result.method, 'clicked_input');
  assert.equal(installed.ref, 'ref_77');
  assert.deepEqual(order, ['watch', 'click']);
  await assert.rejects(
    controller.dispatch(request(controller, 'upload', {ref: 'ref_5', files: [...file, ...file], ...observed}, {leaseId: 'lease1'})),
    /single_file_required/
  );
});

test('uploads report the attached files when the page clears the field in its change handler', t => {
  class HTMLInputElement {
    tagName = 'INPUT'; type = 'file'; isConnected = true; multiple = false; list = [];
    matches() { return true; }
    get files() { return this.list; }
    set files(value) { this.list = value; }
    set value(_) { this.list.length = 0; }
    dispatchEvent(event) { if (event.type === 'change') this.value = ''; }
  }
  const input = new HTMLInputElement();
  const globals = {HTMLInputElement, DataTransfer: class { files = []; items = {add: file => this.files.push(file)}; },
    __switchboard_page_v1__: {token: 'doc1', refs: new Map([['ref_1', new WeakRef(input)]])}};
  Object.assign(globalThis, globals);
  t.after(() => { for (const key of Object.keys(globals)) delete globalThis[key]; });
  const files = [{name: 'notes.md', mimeType: 'text/markdown', base64: 'IyBI'}];
  const expected = {uploaded: 1, names: ['notes.md']};
  assert.deepEqual(installUpload({ref: 'ref_1', documentToken: 'doc1', files}), expected);
  assert.deepEqual(installUploadNode.call(input, {files}), expected);
  assert.equal(input.files.length, 0);
});

test('upload disables chooser interception when no picker opens or when picker lacks backendNodeId', async () => {
  const controller = await paired(mockChrome(), {fileChooserTimeoutMs: 25});
  await select(controller);
  const file = [{name: 'cv.pdf', mimeType: 'application/pdf', base64: 'JVBERi0x'}];
  controller.chrome.page.resolveFileInput = {direct: false};
  await assert.rejects(
    controller.dispatch(request(controller, 'upload', {ref: 'ref_5', files: file, ...observed}, {leaseId: 'lease1'})),
    /no_file_chooser_opened/
  );
  let intercept = controller.chrome.calls.filter(x => x[0] === 'cdp' && x[1] === 'Page.setInterceptFileChooserDialog').map(x => x[2].enabled);
  assert.deepEqual(intercept, [true, false]);

  // A File System Access picker without backendNodeId fails with file_chooser_unsupported.
  const send = controller.chrome.debugger.sendCommand.bind(controller.chrome.debugger);
  controller.chrome.debugger.sendCommand = async (target, method, params) => {
    const out = await send(target, method, params);
    if (method === 'Runtime.evaluate' && pageFunction(params.expression) === 'domClick') {
      queueMicrotask(() => controller.onDebuggerEvent({tabId: target.tabId}, 'Page.fileChooserOpened', {
        frameId: 'frame1', mode: 'selectSingle'
      }));
    }
    return out;
  };
  await assert.rejects(
    controller.dispatch(request(controller, 'upload', {ref: 'ref_5', files: file, ...observed}, {leaseId: 'lease1'})),
    /file_chooser_unsupported/
  );
  intercept = controller.chrome.calls.filter(x => x[0] === 'cdp' && x[1] === 'Page.setInterceptFileChooserDialog').map(x => x[2].enabled);
  assert.deepEqual(intercept, [true, false, true, false]);
});

test('chunked upload stages into the isolated world, clears memory, and enforces 15 MiB limit', async () => {
  const controller = await paired(); await select(controller);
  const chunkBase64 = Buffer.alloc(300 * 1024, 65).toString('base64');
  for (let i = 0; i < 2; i++) {
    const res = controller.stageChunk({
      type: 'upload-chunk', id: `chunk-${i}`, profileId: controller.profileId, chatId: 'chat1',
      sessionId: 'session1', capability: 'cap1', leaseId: 'lease1', uploadId: 'up1',
      fileIndex: 0, totalFiles: 1, chunkIndex: i, totalChunks: 2,
      name: 'big.pdf', mimeType: 'application/pdf', base64: chunkBase64
    });
    assert.deepEqual(res, {staged: true});
  }
  const stagedCalls = [];
  controller.chrome.page.resolveFileInput = {direct: true, ref: 'ref_9', multiple: false};
  controller.chrome.page.stageUploadChunk = args => { stagedCalls.push(args); return {staged: true}; };
  controller.chrome.page.installUpload = args => ({uploaded: 1, stageId: args.stageId});
  const result = await controller.dispatch(request(controller, 'upload', {ref: 'ref_2', uploadId: 'up1', ...observed}, {leaseId: 'lease1'}));
  assert.equal(result.method, 'direct');
  assert.equal(stagedCalls.filter(c => !c.clear).length, 2);
  assert.equal(stagedCalls.filter(c => c.clear).length, 1);
  assert.equal(controller.leases.get('lease1').stagedUpload, undefined);

  // Exceeding 15 MiB fails closed with upload_too_large and drops the buffer.
  const bigChunk = Buffer.alloc(500 * 1024, 66).toString('base64');
  assert.throws(() => {
    for (let i = 0; i < 32; i++) {
      controller.stageChunk({
        type: 'upload-chunk', id: `big-${i}`, profileId: controller.profileId, chatId: 'chat1',
        sessionId: 'session1', capability: 'cap1', leaseId: 'lease1', uploadId: 'up2',
        fileIndex: 0, totalFiles: 1, chunkIndex: i, totalChunks: 32,
        name: 'huge.pdf', mimeType: 'application/pdf', base64: bigChunk
      });
    }
  }, /upload_too_large/);
  assert.equal(controller.leases.get('lease1').stagedUpload, undefined);
});

test('known page errors propagate their exact code instead of generic page_operation_failed', async () => {
  const controller = await paired(); await select(controller);
  controller.chrome.page.resolveElement = {__exception: {exception: {description: 'Error: element_obscured\n    at eval'}}};
  await assert.rejects(
    controller.dispatch(request(controller, 'input', {action: 'click', ref: 'ref_1', ...observed}, {leaseId: 'lease1'})),
    err => err.code === 'element_obscured'
  );
  controller.chrome.page.resolveElement = {__exception: {exception: {description: 'TypeError: unexpected bug'}}};
  await assert.rejects(
    controller.dispatch(request(controller, 'input', {action: 'click', ref: 'ref_1', ...observed}, {leaseId: 'lease1'})),
    err => err.code === 'page_operation_failed'
  );
});

test('installUploadNode injects chunked bytes into a detached file input and fires bubbling composed events', () => {
  const events = [];
  const prevDT = globalThis.DataTransfer;
  const prevHTMLInput = globalThis.HTMLInputElement;
  let setterCalled = false;
  class FakeDataTransfer {
    constructor() { this.list = []; this.items = {add: f => this.list.push(f)}; }
    get files() { return this.list; }
  }
  class FakeHTMLInputElement {}
  Object.defineProperty(FakeHTMLInputElement.prototype, 'files', {
    get() { return this._files; },
    set(v) { setterCalled = true; this._files = v; },
    configurable: true
  });
  globalThis.DataTransfer = FakeDataTransfer;
  globalThis.HTMLInputElement = FakeHTMLInputElement;
  try {
    stageUploadChunk({stageId: 'st1', fileIndex: 0, name: 'cv.pdf', mimeType: 'application/pdf', base64: Buffer.from('hello ').toString('base64')});
    stageUploadChunk({stageId: 'st1', fileIndex: 0, name: 'cv.pdf', mimeType: 'application/pdf', base64: Buffer.from('world').toString('base64')});
    const detachedInput = Object.assign(new FakeHTMLInputElement(), {
      tagName: 'INPUT', type: 'file', disabled: false, multiple: false, isConnected: false, value: 'C:\\fakepath\\cv.pdf',
      dispatchEvent(ev) { events.push({type: ev.type, bubbles: ev.bubbles, composed: ev.composed}); }
    });
    const out = installUploadNode.call(detachedInput, {stageId: 'st1'});
    assert.equal(setterCalled, true);
    assert.equal(detachedInput.value, '');
    assert.equal(out.uploaded, 1);
    assert.deepEqual(out.names, ['cv.pdf']);
    assert.equal(detachedInput._files[0].size, 11);
    assert.deepEqual(events, [
      {type: 'input', bubbles: true, composed: true},
      {type: 'change', bubbles: true, composed: true}
    ]);
    assert.equal(globalThis.__switchboard_upload_stage_v1__.has('st1'), false);
  } finally {
    globalThis.DataTransfer = prevDT;
    globalThis.HTMLInputElement = prevHTMLInput;
    delete globalThis.__switchboard_upload_stage_v1__;
  }
});

test('observePage flags truncation at 200 controls on read and scans past 200 on find', () => {
  const prevDoc = globalThis.document;
  const prevNode = globalThis.Node;
  const prevNodeFilter = globalThis.NodeFilter;
  const prevLocation = globalThis.location;
  const prevStyle = globalThis.getComputedStyle;
  const buttons = Array.from({length: 250}, (_, index) => ({
    nodeType: 1, tagName: 'BUTTON', disabled: false,
    innerText: index === 249 ? 'Upload resume' : `Saved resume ${index}`,
    matches: sel => sel.includes('button'),
    closest: () => null,
    getAttribute: () => null,
    shadowRoot: null
  }));
  let cursor = 0;
  globalThis.Node = {ELEMENT_NODE: 1, TEXT_NODE: 3};
  globalThis.NodeFilter = {SHOW_ELEMENT: 1, SHOW_TEXT: 4};
  globalThis.location = {href: 'https://www.linkedin.com/jobs/view/1/'};
  globalThis.getComputedStyle = () => ({display: 'block', visibility: 'visible'});
  globalThis.document = {
    title: 'LinkedIn', body: {},
    createTreeWalker: () => { cursor = 0; return {nextNode: () => buttons[cursor++] || null}; },
    querySelectorAll: () => [],
    getElementById: () => null
  };
  try {
    const read = observePage({});
    assert.equal(read.controls.length, 200);
    assert.equal(read.truncated, true);
    const found = observePage({query: 'Upload resume'});
    assert.equal(found.controls[0].name, 'Upload resume');
    // controlsOnly scans up to 800 controls without text budget truncation and skips non-interactive roles.
    const controlsOnly = observePage({controlsOnly: true});
    assert.equal(controlsOnly.controls.length, 250);
    assert.equal(controlsOnly.truncated, false);
    assert.equal(controlsOnly.text, '');
    assert.equal(controlsOnly.controls[249].name, 'Upload resume');
  } finally {
    globalThis.document = prevDoc;
    globalThis.Node = prevNode;
    globalThis.NodeFilter = prevNodeFilter;
    globalThis.location = prevLocation;
    globalThis.getComputedStyle = prevStyle;
    delete globalThis.__switchboard_page_v1__;
  }
});

test('readComboboxOptions returns visible listbox options with live refs', () => {
  const prevDoc = globalThis.document;
  const prevStyle = globalThis.getComputedStyle;
  const opt1 = {
    innerText: 'Warsaw, Mazowieckie, Poland', textContent: 'Warsaw, Mazowieckie, Poland',
    getAttribute: k => (k === 'aria-selected' ? 'true' : null),
    closest: () => null, getBoundingClientRect: () => ({width: 200, height: 30})
  };
  const opt2 = {
    innerText: 'Krakow, Poland', textContent: 'Krakow, Poland',
    getAttribute: () => null,
    closest: () => null, getBoundingClientRect: () => ({width: 200, height: 30})
  };
  const combo = {
    isConnected: true,
    getAttribute: k => ({role: 'combobox', 'aria-expanded': 'true', 'aria-controls': 'lb1'}[k] || null),
    closest: () => null
  };
  const plain = {
    isConnected: true, getAttribute: () => null, closest: () => null
  };
  globalThis.getComputedStyle = () => ({display: 'block', visibility: 'visible'});
  globalThis.document = {
    activeElement: combo,
    getElementById: id => id === 'lb1' ? {querySelectorAll: () => [opt1, opt2]} : null,
    querySelectorAll: () => []
  };
  const refs = new Map([['ref_1', new WeakRef(combo)], ['ref_2', new WeakRef(plain)]]);
  const elements = new WeakMap([[combo, 'ref_1'], [plain, 'ref_2']]);
  globalThis.__switchboard_page_v1__ = {token: 'tok-cb', next: 2, refs, elements};
  try {
    const res = readComboboxOptions({ref: 'ref_1', documentToken: 'tok-cb'});
    assert.equal(res.optionsCount, 2);
    assert.equal(res.options.length, 2);
    assert.equal(res.options[0].name, 'Warsaw, Mazowieckie, Poland');
    assert.equal(res.options[0].selected, true);
    assert.match(res.options[0].ref, /^ref_\d+$/);
    assert.equal(refs.get(res.options[0].ref)?.deref(), opt1);
    assert.equal(readComboboxOptions({ref: 'ref_2', documentToken: 'tok-cb'}), null);
  } finally {
    globalThis.document = prevDoc;
    globalThis.getComputedStyle = prevStyle;
    delete globalThis.__switchboard_page_v1__;
  }
});

test('batch input validates steps, runs multiple fields in one call, and stops on mid-batch error', async () => {
  const controller = await paired(); await select(controller);
  // Validation rejects empty, >15, coordinates, missing ref, nested batch.
  for (const bad of [
    {action: 'batch', steps: []},
    {action: 'batch', ref: 'ref_1', steps: [{action: 'click', ref: 'ref_1'}]},
    {action: 'batch', steps: [{action: 'click', ref: 'ref_1', x: 1, y: 2}]},
    {action: 'batch', steps: [{action: 'batch', ref: 'ref_1'}]},
    {action: 'batch', steps: Array.from({length: 16}, () => ({action: 'click', ref: 'ref_1'}))}
  ]) {
    await assert.rejects(controller.dispatch(request(controller, 'input', {...bad, ...observed}, {leaseId: 'lease1'})));
  }

  // Happy path: type + set_value + click in one batch call.
  controller.chrome.page.selectOption = {selected: 'Poland'};
  const ok = await controller.dispatch(request(controller, 'input', {
    action: 'batch', ...observed,
    steps: [
      {action: 'type', ref: 'ref_1', text: 'Daniil'},
      {action: 'set_value', ref: 'ref_3', value: 'Poland'},
      {action: 'click', ref: 'ref_2'}
    ]
  }, {leaseId: 'lease1'}));
  assert.equal(ok.performed, 'batch');
  assert.equal(ok.completed, 3);
  assert.equal(ok.total, 3);
  assert.equal(ok.results.length, 3);
  assert.equal(ok.results[1].selected, 'Poland');

  // Mid-batch failure: second step hits stale_document; stops cleanly and reports completed=1, stoppedAt=1.
  let infoCalls = 0;
  const origSend = controller.chrome.debugger.sendCommand.bind(controller.chrome.debugger);
  controller.chrome.debugger.sendCommand = async (target, method, params) => {
    if (method === 'Runtime.evaluate' && params.expression?.includes('pageInfo')) {
      infoCalls++;
      if (infoCalls >= 2) {
        return {result: {value: {documentToken: 'different-token', url: 'https://example.test/', devicePixelRatio: 1, viewport: {width: 800, height: 600}}}};
      }
    }
    return origSend(target, method, params);
  };
  const partial = await controller.dispatch(request(controller, 'input', {
    action: 'batch', ...observed,
    steps: [
      {action: 'click', ref: 'ref_1'},
      {action: 'click', ref: 'ref_2'},
      {action: 'click', ref: 'ref_3'}
    ]
  }, {leaseId: 'lease1'}));
  assert.equal(partial.performed, 'batch');
  assert.equal(partial.completed, 1);
  assert.equal(partial.stoppedAt, 1);
  assert.equal(partial.error, 'stale_document');
});

test('cross-origin iframe coordinates reject on inactive tab instead of stealing focus', async () => {
  const controller = await paired(); await select(controller);
  await shot(controller);
  controller.chrome.tabsById.get(10).active = false;
  controller.chrome.page.inspectPoint = {crossFrame: true};
  controller.chrome.calls.length = 0;
  await assert.rejects(
    controller.dispatch(request(controller, 'input', {action: 'click', x: 50, y: 50, ...observed}, {leaseId: 'lease1'})),
    /active_tab_required/
  );
  assert.equal(controller.chrome.calls.some(c => c[0] === 'update'), false);
  assert.equal(inputs(controller.chrome.calls).length, 0);
});

test('inspectFocus, domClick, domType, domKey and domScroll work in a background document', async () => {
  const events = [];
  let clicked = 0;
  let scrolled = null;
  const fakeWindow = {
    MouseEvent: class { constructor(type, init) { this.type = type; Object.assign(this, init); } },
    PointerEvent: class { constructor(type, init) { this.type = type; Object.assign(this, init); } },
    KeyboardEvent: class { constructor(type, init) { this.type = type; Object.assign(this, init); this.defaultPrevented = false; } },
    InputEvent: class { constructor(type, init) { this.type = type; Object.assign(this, init); } },
    WheelEvent: class { constructor(type, init) { this.type = type; Object.assign(this, init); } },
    Event: class { constructor(type, init) { this.type = type; Object.assign(this, init); } },
    HTMLInputElement: {prototype: Object.defineProperty({}, 'value', {set(v) { this._value = v; }, configurable: true})},
    getComputedStyle: () => ({overflowY: 'visible', overflowX: 'visible'}),
    scrollBy: opts => { scrolled = opts; }
  };
  const inputEl = {
    tagName: 'INPUT', type: 'text', isConnected: true, disabled: false, _value: '',
    get value() { return this._value; }, set value(v) { this._value = v; },
    selectionStart: 0, selectionEnd: 0,
    setSelectionRange(a, b) { this.selectionStart = a; this.selectionEnd = b; },
    matches: () => false, getAttribute: () => '',
    scrollIntoView() {}, getBoundingClientRect: () => ({x: 10, y: 20, width: 100, height: 30}),
    getRootNode: () => fakeDoc,
    focus() { fakeDoc.activeElement = inputEl; },
    click() { clicked++; },
    select() { this.selectionStart = 0; this.selectionEnd = this._value.length; },
    dispatchEvent(ev) { events.push(ev.type); return true; },
    parentElement: null
  };
  const fakeDoc = {
    hasFocus: () => false,
    activeElement: inputEl,
    body: {tagName: 'BODY'},
    documentElement: {tagName: 'HTML'},
    scrollingElement: {tagName: 'HTML'},
    defaultView: fakeWindow,
    elementFromPoint: () => inputEl,
    execCommand: () => false,
    querySelectorAll: () => [inputEl]
  };
  inputEl.ownerDocument = fakeDoc;
  const prevDoc = globalThis.document, prevWin = globalThis.window, prevState = globalThis.__switchboard_page_v1__;
  try {
    globalThis.document = fakeDoc;
    globalThis.window = fakeWindow;
    globalThis.__switchboard_page_v1__ = {token: 'doc1', refs: new Map([['ref_1', new WeakRef(inputEl)]])};
    // Background tab has document.hasFocus() === false, yet inspectFocus still verifies activeElement.
    assert.deepEqual(inspectFocus(), {focused: true, crossFrame: false, sensitive: false, editable: true, tag: 'input'});
    domClick({ref: 'ref_1', documentToken: 'doc1', button: 'left', count: 1});
    assert.equal(clicked, 1);
    await domType({ref: 'ref_1', documentToken: 'doc1', text: 'hello'});
    assert.equal(inputEl.value, 'hello');
    assert.ok(events.includes('input'));
    domKey({key: 'Backspace', code: 'Backspace', keyCode: 8, modifiers: 0});
    assert.equal(inputEl.value, 'hell');
    domKey({key: 'a', code: 'KeyA', keyCode: 65, modifiers: 4, command: 'selectAll'});
    assert.equal(inputEl.selectionStart, 0);
    assert.equal(inputEl.selectionEnd, 4);
    domScroll({x: 20, y: 20, deltaX: 0, deltaY: 250});
    assert.deepEqual(scrolled, {left: 0, top: 250, behavior: 'instant'});
  } finally {
    globalThis.document = prevDoc;
    globalThis.window = prevWin;
    globalThis.__switchboard_page_v1__ = prevState;
  }
});

// A contenteditable whose editor handles the event types in `handles`, as Slate, ProseMirror and Draft.js do.
async function withEditor(handles, run) {
  const log = [];
  class Ev { constructor(type, init) { Object.assign(this, init, {type}); } }
  const range = {collapsed: true, startContainer: null, startOffset: 0, endContainer: null, endOffset: 0};
  const view = {KeyboardEvent: Ev, InputEvent: Ev, StaticRange: class { constructor(init) { this.init = init; } },
    getSelection: () => ({rangeCount: 1, anchorNode: el, getRangeAt: () => range})};
  const doc = {
    defaultView: view, body: {},
    createEvent: () => ({initTextEvent(type, bubbles, cancelable, target, data) { Object.assign(this, {type, data}); }}),
    execCommand(command, ui, value) { log.push(`exec:${command}:${value}`); return true; }
  };
  const el = {
    tagName: 'DIV', isContentEditable: true, isConnected: true, ownerDocument: doc,
    matches: () => false, getAttribute: () => null, contains: node => node === el,
    dispatchEvent(ev) {
      log.push([ev.type, ev.inputType || ev.key, ev.shiftKey && 'shift', ev.data].filter(Boolean).join(':'));
      if (ev.type === 'beforeinput' && ev.inputType === 'insertText') assert.equal(ev.targetRanges[0].init, range);
      return !handles.includes(ev.type);
    }
  };
  doc.activeElement = el;
  const previous = globalThis.document;
  globalThis.document = doc;
  try { await run(log); } finally { globalThis.document = previous; }
}
test('typing into a rich-text editor sends beforeinput and leaves the DOM to an editor that handles it', async () => {
  await withEditor(['beforeinput'], async log => {
    await domType({text: 'one\ntwo'});
    assert.deepEqual(log, ['beforeinput:insertText:one', 'keydown:Enter:shift', 'beforeinput:insertLineBreak', 'keyup:Enter:shift',
      'beforeinput:insertText:two']);
  });
  await withEditor(['textInput'], async log => {
    await domType({text: 'one'});
    assert.deepEqual(log, ['beforeinput:insertText:one', 'textInput:one']);
  });
  await withEditor([], async log => {
    await domType({text: 'one\n'});
    assert.deepEqual(log, ['beforeinput:insertText:one', 'textInput:one', 'exec:insertText:one',
      'keydown:Enter:shift', 'beforeinput:insertLineBreak', 'exec:insertLineBreak:null', 'keyup:Enter:shift']);
  });
});
test('keys edit a rich-text editor through beforeinput unless its keydown handler took them', async () => {
  await withEditor(['keydown'], async log => {
    domKey({key: 'Enter', code: 'Enter', keyCode: 13, modifiers: 0});
    assert.deepEqual(log, ['keydown:Enter', 'keyup:Enter']);
  });
  await withEditor(['beforeinput'], async log => {
    domKey({key: 'Enter', code: 'Enter', keyCode: 13, modifiers: 0});
    domKey({key: 'Enter', code: 'Enter', keyCode: 13, modifiers: 8});
    domKey({key: 'Backspace', code: 'Backspace', keyCode: 8, modifiers: 0});
    domKey({key: ' ', code: 'Space', keyCode: 32, modifiers: 0, text: ' '});
    assert.deepEqual(log.filter(x => /^(beforeinput|exec)/.test(x)), ['beforeinput:insertParagraph', 'beforeinput:insertLineBreak',
      'beforeinput:deleteContentBackward', 'beforeinput:insertText: ']);
  });
});
test('a decoration over a field does not obscure it, but anything unrelated does', () => {
  const box = (x, y, width, height) => ({left: x, top: y, right: x + width, bottom: y + height});
  const node = (tagName, rect, children = []) => {
    const self = {tagName, children, parentElement: null, getBoundingClientRect: () => rect,
      contains: other => self === other || children.some(child => child.contains(other)),
      isControl: ['INPUT', 'BUTTON', 'LABEL'].includes(tagName),
      closest: () => self.isControl ? self : self.parentElement?.closest() || null,
      querySelectorAll: () => children.flatMap(child => [...(child.isControl ? [child] : []), ...child.querySelectorAll()])};
    for (const child of children) child.parentElement = self;
    return self;
  };
  const check = (field, hit, body) => {
    const doc = {body, elementFromPoint: () => hit};
    for (let n = field; n; n = n.parentElement) n.ownerDocument = doc;
    field.getRootNode = () => doc;
    return isObscured(field, 10, 10);
  };
  const field = () => node('INPUT', box(0, 0, 40, 24));
  let input = field(), cover = node('DIV', box(0, 0, 44, 24));
  assert.equal(check(input, cover, node('BODY', box(0, 0, 800, 600), [node('DIV', box(0, 0, 44, 24), [cover, input])])), false);
  // A slider inside a label bound to the field through `for`.
  input = field(); cover = node('SPAN', box(0, 0, 400, 24));
  const label = Object.assign(node('LABEL', box(0, 0, 400, 24), [cover]), {control: input});
  assert.equal(check(input, cover, node('BODY', box(0, 0, 800, 600), [input, label])), false);
  // A backdrop, another control in the same wrapper, and a sibling directly under body.
  input = field(); cover = node('DIV', box(0, 0, 800, 600));
  assert.equal(check(input, cover, node('BODY', box(0, 0, 800, 600), [node('DIV', box(0, 0, 800, 600), [input, cover])])), true);
  input = field(); cover = node('DIV', box(0, 0, 40, 24));
  assert.equal(check(input, cover, node('BODY', box(0, 0, 800, 600), [node('DIV', box(0, 0, 90, 24), [input, cover, node('BUTTON', box(50, 0, 40, 24))])])), true);
  input = field(); cover = node('DIV', box(0, 0, 40, 24));
  assert.equal(check(input, cover, node('BODY', box(0, 0, 800, 600), [input, cover])), true);
});

// A focused text field in which execCommand and the page's own listeners are under the test's control.
async function withField({tagName = 'INPUT', value = '', start = 0, end = value.length, exec, cancel = [], onInput}, run) {
  const log = [], listeners = new Set();
  class Ev { constructor(type, init) { Object.assign(this, init, {type}); } }
  const proto = Object.defineProperty({}, 'value', {set(v) { this.current = v; }, configurable: true});
  const view = {KeyboardEvent: Ev, InputEvent: Ev, HTMLInputElement: {prototype: proto}, HTMLTextAreaElement: {prototype: proto}};
  const el = {
    tagName, type: 'text', isConnected: true, current: value, selectionStart: start, selectionEnd: end,
    get value() { return this.current; },
    setSelectionRange(a, b) { this.selectionStart = a; this.selectionEnd = b; },
    form: {requestSubmit: () => log.push('submit')}, click: () => log.push('click'),
    matches: () => false, getAttribute: () => null,
    addEventListener: (type, listener) => { if (type === 'input') listeners.add(listener); },
    removeEventListener: (type, listener) => listeners.delete(listener),
    dispatchEvent(ev) {
      log.push(ev.type);
      if (ev.type === 'input') { for (const listener of [...listeners]) listener(ev); onInput?.(el); }
      return !cancel.includes(ev.type);
    }
  };
  // Chrome's own edit: replaces the selection, moves the caret, then fires input.
  const native = text => {
    el.current = el.current.slice(0, el.selectionStart) + text + el.current.slice(el.selectionEnd);
    el.selectionStart = el.selectionEnd = el.selectionStart + text.length;
    el.dispatchEvent(new Ev('input', {}));
    return true;
  };
  const doc = {defaultView: view, body: {}, activeElement: el, execCommand: (command, ui, text) => exec ? exec(el, text, native) : native(text)};
  el.ownerDocument = doc;
  const previous = globalThis.document;
  globalThis.document = doc;
  try { await run(el, log); } finally { globalThis.document = previous; }
  assert.equal(listeners.size, 0);
}
test('typing the text that is already selected replaces it instead of doubling it', async () => {
  await withField({value: 'foo'}, async (el, log) => {
    await domType({text: 'foo'});
    assert.equal(el.value, 'foo');
    assert.deepEqual(log, ['input']);
  });
  // The page hides the input event: the replaced selection alone proves the edit.
  const silent = (el, text) => { el.selectionStart = el.selectionEnd = el.selectionStart + text.length; return true; };
  await withField({value: 'foo', exec: silent}, async el => {
    await domType({text: 'foo'});
    assert.equal(el.value, 'foo');
  });
  await withField({value: 'a'}, async el => {
    domKey({key: 'a', code: 'KeyA', keyCode: 65, modifiers: 0, text: 'a'});
    assert.equal(el.value, 'a');
  });
  await withField({value: ' '}, async el => {
    domKey({key: ' ', code: 'Space', keyCode: 32, modifiers: 0, text: ' '});
    assert.equal(el.value, ' ');
  });
  await withField({tagName: 'TEXTAREA', value: '\n'}, async el => {
    domKey({key: 'Enter', code: 'Enter', keyCode: 13, modifiers: 0, text: '\r'});
    assert.equal(el.value, '\n');
  });
});
test('typing falls back to setting the value only when the browser changed nothing', async () => {
  for (const exec of [() => false, () => true]) {
    await withField({value: 'one two', start: 4, end: 7, exec}, async (el, log) => {
      await domType({text: 'six'});
      assert.equal(el.value, 'one six');
      assert.deepEqual(log, ['input']);
    });
  }
  // A page that rejects the character in its own input handler keeps its decision.
  await withField({value: '12', start: 2, onInput: el => { el.current = '12'; }}, async (el, log) => {
    await domType({text: 'x'});
    assert.equal(el.value, '12');
    assert.deepEqual(log, ['input']);
  });
});
test('Enter and Space do nothing by themselves with a shortcut modifier or a cancelled keypress', async () => {
  const enter = {key: 'Enter', code: 'Enter', keyCode: 13, text: '\r'}, space = {key: ' ', code: 'Space', keyCode: 32, text: ' '};
  for (const modifiers of [1, 2, 4]) {
    await withField({}, async (el, log) => { domKey({...enter, modifiers}); assert.deepEqual(log, ['keydown', 'keyup']); });
    await withField({tagName: 'TEXTAREA'}, async el => {
      domKey({...enter, modifiers}); domKey({...space, modifiers});
      assert.equal(el.value, '');
    });
    await withField({tagName: 'BUTTON'}, async (el, log) => {
      domKey({...enter, modifiers}); domKey({...space, modifiers});
      assert.equal(log.includes('click'), false);
    });
  }
  await withField({cancel: ['keypress']}, async (el, log) => {
    domKey({...enter, modifiers: 0}); domKey({...space, modifiers: 0});
    domKey({key: 'a', code: 'KeyA', keyCode: 65, modifiers: 0, text: 'a'});
    assert.equal(el.value, '');
    assert.equal(log.includes('submit'), false);
  });
  await withField({}, async (el, log) => { domKey({...enter, modifiers: 0}); assert.ok(log.includes('submit')); });
  await withField({}, async el => { domKey({...space, modifiers: 8}); assert.equal(el.value, ' '); });
});
test('select all in a rich-text editor selects that editor and not the whole page', async () => {
  await withEditor([], async log => {
    const el = document.activeElement, selected = [];
    document.defaultView.getSelection = () => ({selectAllChildren: node => selected.push(node)});
    domKey({key: 'a', code: 'KeyA', keyCode: 65, modifiers: 4, command: 'selectAll'});
    assert.deepEqual(selected, [el]);
    assert.deepEqual(log, ['keydown:a', 'keyup:a']);
  });
});
test('a field inside a shadow root is compared with its cover across the shadow boundary', () => {
  const box = (width, height) => ({left: 0, top: 0, right: width, bottom: height});
  const node = (tagName, rect, extra = {}) => {
    const self = {tagName, parentElement: null, getBoundingClientRect: () => rect, contains: other => other === self,
      closest: () => ['INPUT', 'BUTTON', 'LABEL'].includes(tagName) ? self : null, querySelectorAll: () => [], ownerDocument: {body: null}, ...extra};
    return self;
  };
  const shadow = (hostRect, children, hit) => {
    const host = node('X-FIELD', hostRect), root = {host, ownerDocument: {body: null}, elementFromPoint: () => hit(host),
      contains: other => other === root || children.includes(other), querySelectorAll: () => children.filter(c => c.closest())};
    host.shadowRoot = root;
    host.getRootNode = () => ({});
    for (const child of children) child.getRootNode = () => root;
    return host;
  };
  // A placeholder beside the field, both directly under the shadow root.
  let input = node('INPUT', box(40, 24)), cover = node('SPAN', box(40, 24));
  shadow(box(400, 300), [input, cover], () => cover);
  assert.equal(isObscured(input, 10, 10), false);
  // Another control in the same shadow root still counts.
  input = node('INPUT', box(40, 24)); cover = node('SPAN', box(40, 24));
  shadow(box(400, 300), [input, cover, node('BUTTON', box(40, 24))], () => cover);
  assert.equal(isObscured(input, 10, 10), true);
  // The hit is retargeted to the component that holds the field, or to a label around that component.
  input = node('INPUT', box(40, 24));
  shadow(box(400, 300), [input], host => host);
  assert.equal(isObscured(input, 10, 10), false);
  input = node('INPUT', box(40, 24));
  const label = node('LABEL', box(400, 300), {control: null});
  const host = shadow(box(400, 300), [input], () => label);
  label.contains = other => other === label || other === host;
  assert.equal(isObscured(input, 10, 10), false);
  // An overlay of the page above the component.
  input = node('INPUT', box(40, 24));
  shadow(box(400, 300), [input], () => node('DIV', box(800, 600)));
  assert.equal(isObscured(input, 10, 10), true);
});
// Native ports that keep their listeners, so a test can deliver messages and disconnect.
function withPorts(chrome) {
  const ports = [];
  chrome.runtime.connectNative = () => {
    const port = {sent: [], closed: false, disconnect() { this.closed = true; }, postMessage(value) { this.sent.push(value); },
      onMessage: {addListener(fn) { port.message = fn; }}, onDisconnect: {addListener(fn) { port.drop = fn; }}};
    ports.push(port);
    return port;
  };
  return ports;
}
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
const welcomeFor = (controller, more = {}) => ({type: 'welcome', version: 1, profileId: controller.profileId, paired: true,
  sessionId: 'session1', capability: 'cap1', runtimeRevision: 9, ...more});
async function connected(options, more) {
  const chrome = mockChrome(), ports = withPorts(chrome);
  const controller = new Controller(chrome, {reconnectDelaysMs: [5, 5], ...options});
  await controller.initialize(); await controller.connect();
  ports[0].message(welcomeFor(controller, more)); await controller.queue;
  chrome.alarmCalls.length = 0;
  return {chrome, ports, controller};
}
const alarmCount = chrome => chrome.alarmCalls.filter(x => x[0] === 'create' && x[1] === 'reconnect' && x[2].periodInMinutes === 0.5).length;

test('after an operation timeout the transport reconnects only once Chrome settles the hung call', async () => {
  const {chrome, ports, controller} = await connected({operationTimeoutMs: 10});
  let finish;
  chrome.tabs.query = () => new Promise(resolve => { finish = resolve; });
  const hung = request(controller, 'list');
  ports[0].message(hung);
  await controller.queue;
  assert.equal(ports[0].closed, true);
  await pause(40);
  assert.equal(controller.quarantined, true);
  assert.equal(ports.length, 1);
  assert.ok(alarmCount(chrome) > 1, 'a blocked attempt schedules the next one');
  finish([]);
  await pause(30);
  assert.equal(ports.length, 2);
  assert.deepEqual(ports[1].sent.map(x => x.type), ['hello']);
  assert.equal(ports[1].sent[0].lastDisconnectReason, 'operation_timeout_unknown_outcome');
  assert.equal(controller.session, null);
  ports[1].message(welcomeFor(controller, {sessionId: 'session2', capability: 'cap2'})); await controller.queue;
  assert.equal(controller.status().connected, true);
  assert.equal(controller.hello().lastDisconnectReason, undefined);
  assert.equal(controller.reconnectTimer, null);
  assert.deepEqual(chrome.alarmCalls.at(-1), ['clear', 'reconnect']);
  assert.ok(!ports[1].sent.some(x => x.id === hung.id));
});

test('failed connection attempts back off, keep the alarm and report the first reason', async () => {
  const {chrome, ports, controller} = await connected();
  const connectNative = chrome.runtime.connectNative;
  let attempts = 0;
  chrome.runtime.connectNative = () => { attempts++; throw new Error('host missing'); };
  ports[0].drop();
  assert.equal(controller.error, 'native_disconnected');
  await pause(50);
  assert.equal(attempts, 2);
  assert.equal(controller.error, 'host missing');
  assert.equal(alarmCount(chrome), 3);
  chrome.runtime.connectNative = connectNative;
  await controller.connect();
  assert.equal(ports[1].sent[0].lastDisconnectReason, 'native_disconnected');
  ports[0].drop();
  assert.ok(controller.port, 'a late event of the old port does not affect the new one');
});

test('one popup reconnect waits for the welcome or the disconnect and drops the stale error', async () => {
  const {ports, controller} = await connected({reconnectDelaysMs: []});
  ports[0].drop();
  assert.equal(controller.status().error, 'native_disconnected');
  const welcomed = controller.reconnect();
  assert.equal(controller.error, null);
  ports[1].message(welcomeFor(controller, {sessionId: 'session2', capability: 'cap2'}));
  const state = await welcomed;
  assert.deepEqual([state.connected, state.paired, state.error], [true, true, null]);
  // Already connected: no new port and no wait.
  assert.equal((await controller.reconnect(60000)).connected, true);
  assert.equal(ports.length, 2);
  ports[1].drop();
  const dropped = controller.reconnect(60000);
  ports[2].drop();
  assert.deepEqual([(await dropped).connected, controller.error], [false, 'native_disconnected']);
  const mismatched = controller.reconnect(60000);
  ports[3].message(welcomeFor(controller, {version: 2}));
  assert.equal((await mismatched).error, 'protocol_mismatch');
  ports[3].drop();
  const silent = await controller.reconnect(10);
  assert.deepEqual([silent.connected, silent.paired, silent.error], [true, false, null]);
});

test('heartbeat keeps an answering port and replaces a silent one', async () => {
  const {ports, controller} = await connected({heartbeatTimeoutMs: 15});
  await select(controller);
  await controller.heartbeat();
  assert.deepEqual(ports[0].sent.at(-1), {type: 'ping'});
  ports[0].message({type: 'pong'});
  await pause(30);
  assert.equal(ports[0].closed, false);
  assert.equal(controller.leases.size, 1);
  await controller.heartbeat();
  await pause(50);
  assert.equal(ports[0].closed, true);
  assert.equal(controller.leases.size, 0);
  assert.equal(ports.length, 2);
  assert.equal(ports[1].sent[0].lastDisconnectReason, 'heartbeat_timeout');
});

test('heartbeat never pings an older coordinator and connects without a port', async () => {
  const {ports, controller} = await connected({}, {runtimeRevision: 8});
  await controller.heartbeat();
  assert.deepEqual(ports[0].sent.map(x => x.type), ['hello']);
  controller.port = null;
  await controller.heartbeat();
  assert.equal(ports.length, 2);
});

test('silent handshake times out and reconnects while an unpaired welcome stays open', async () => {
  const chrome = mockChrome(), ports = withPorts(chrome);
  const controller = new Controller(chrome, {handshakeTimeoutMs: 25, reconnectDelaysMs: [5]});
  await controller.initialize();
  await controller.connect();
  await pause(35);
  assert.equal(ports[0].closed, true);
  assert.equal(ports.length, 2);
  assert.equal(ports[1].sent[0].lastDisconnectReason, 'handshake_timeout');
  ports[1].message({type: 'welcome', version: 1, profileId: controller.profileId, paired: false});
  await pause(40);
  assert.equal(ports[1].closed, false);
  await controller.heartbeat();
  assert.equal(ports[1].closed, false);
});

test('heartbeat drops a wedged pre-welcome port whose handshake timer is absent', async () => {
  const chrome = mockChrome(), ports = withPorts(chrome);
  const controller = new Controller(chrome, {handshakeTimeoutMs: 60000, reconnectDelaysMs: [5]});
  await controller.initialize();
  await controller.connect();
  controller.clearHandshakeTimer();
  await controller.heartbeat();
  assert.equal(ports[0].closed, true);
  await pause(20);
  assert.equal(ports.length, 2);
  assert.equal(ports[1].sent[0].lastDisconnectReason, 'handshake_timeout');
});

test('welcome auto-reloads unpacked extension once when coordinator reports a newer version and no leases are active', async () => {
  const chrome = mockChrome(), ports = withPorts(chrome);
  let reloads = 0;
  chrome.runtime.getManifest = () => ({version: '1.5.11'});
  chrome.runtime.reload = () => { reloads++; };
  const controller = new Controller(chrome, {reconnectDelaysMs: []});
  await controller.initialize();
  await controller.connect();
  assert.equal(ports[0].sent[0].extensionVersion, '1.5.11');
  // Same or older version: never reloads.
  ports[0].message(welcomeFor(controller, {extensionVersion: '1.5.11'}));
  await pause(5);
  assert.equal(reloads, 0);
  // Newer version while idle: reloads once and records lastAutoReloadedVersion.
  ports[0].message(welcomeFor(controller, {extensionVersion: '1.5.12'}));
  await pause(5);
  assert.equal(reloads, 1);
  // Same target version again (loop guard if user loaded extension from a custom folder): does not reload again.
  ports[0].message(welcomeFor(controller, {extensionVersion: '1.5.12'}));
  await pause(5);
  assert.equal(reloads, 1);
  // Newer version while a lease or pending op is active: skips reload.
  controller.pending = 1;
  ports[0].message(welcomeFor(controller, {extensionVersion: '1.5.13'}));
  await pause(5);
  assert.equal(reloads, 1);
});

test('worker creates the keepalive alarm and reconnects on alarms and Chrome activity', async () => {
  const chrome = mockChrome(), ports = withPorts(chrome), listeners = {};
  const on = name => ({addListener(fn) { listeners[name] = fn; }});
  Object.assign(chrome.runtime, {onInstalled: on('installed'), onStartup: on('startup'), onMessage: on('message')});
  Object.assign(chrome.alarms, {onAlarm: on('alarm'), async get() {}});
  Object.assign(chrome.tabs, {onUpdated: on('updated'), onRemoved: on('removed'), onActivated: on('activated'), onCreated: on('created')});
  Object.assign(chrome.debugger, {onDetach: on('detach'), onEvent: on('event')});
  chrome.windows = {onFocusChanged: on('focus')};
  globalThis.chrome = chrome;
  try {
    await import('./worker.js');
    await pause(5);
    assert.ok(chrome.alarmCalls.some(x => x[0] === 'create' && x[1] === 'keepalive' && x[2].periodInMinutes === 0.5));
    assert.equal(ports.length, 1);
    for (const [name, ...args] of [['installed'], ['startup'], ['focus', 1], ['activated', {}], ['created', {}],
      ['updated', 1, {status: 'complete'}], ['alarm', {name: 'reconnect'}], ['alarm', {name: 'keepalive'}]]) {
      const before = ports.length;
      ports.at(-1).drop();
      listeners[name](...args);
      await pause(1);
      assert.equal(ports.length, before + 1, name);
    }
  } finally { delete globalThis.chrome; }
});

test('release(close: true) accepts beforeunload dialogs on agent-created tabs without hanging or disconnecting', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome, {operationTimeoutMs: 50});
  await controller.connect();
  const opened = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/sql/1'}, {leaseId: 'createdLease'}));
  await new Promise(resolve => setImmediate(resolve));
  const originalSend = chrome.debugger.sendCommand;
  let resolveRemove;
  chrome.debugger.sendCommand = async (target, method, params) => {
    const out = await originalSend(target, method, params);
    if (method === 'Page.handleJavaScriptDialog' && target.tabId === opened.tabId && params.accept === true) {
      chrome.tabsById.delete(opened.tabId);
      await controller.detach(opened.tabId, true);
      resolveRemove?.();
    }
    return out;
  };
  chrome.tabs.remove = async id => {
    chrome.calls.push(['remove', id]);
    await new Promise(resolve => {
      resolveRemove = resolve;
      controller.onDebuggerEvent({tabId: id}, 'Page.javascriptDialogOpening', {url: 'https://example.org/sql/1', type: 'beforeunload'});
    });
  };
  chrome.calls.length = 0;
  const release = request(controller, 'release', {close: true}, {leaseId: 'createdLease'});
  controller.receive(release);
  const list = request(controller, 'list');
  controller.receive(list);
  await controller.queue;
  const releaseReply = chrome.calls.find(x => x[0] === 'post' && x[1].id === release.id)?.[1];
  const listReply = chrome.calls.find(x => x[0] === 'post' && x[1].id === list.id)?.[1];
  assert.deepEqual(releaseReply.result, {released: true, closed: true});
  assert.equal(listReply.error, undefined);
  assert.equal(controller.status().connected, true);
  assert.equal(controller.quarantined, false);
  assert.equal(controller.leases.size, 0);
  assert.equal(controller.closingTabs.size, 0);
  assert.equal(controller.attached.size, 0);
  assert.ok(!chrome.tabsById.has(opened.tabId));
  assert.ok(chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.handleJavaScriptDialog' && x[2].accept === true));
  assert.ok(!chrome.calls.some(x => x[0] === 'post' && x[1].event === 'detached'));
});

test('release(close: true) attaches when needed, clears an existing beforeunload dialog, and falls back on attach conflict', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome);
  const first = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/dirty'}, {leaseId: 'leaseA'}));
  await new Promise(resolve => setImmediate(resolve));
  // Simulate a tab that has not attached yet when release(close: true) runs.
  controller.attached.delete(first.tabId);
  chrome.calls.length = 0;
  let resolveRemove;
  const originalSend = chrome.debugger.sendCommand;
  chrome.debugger.sendCommand = async (target, method, params) => {
    const out = await originalSend(target, method, params);
    if (method === 'Page.handleJavaScriptDialog' && target.tabId === first.tabId) {
      chrome.tabsById.delete(first.tabId);
      resolveRemove?.();
    }
    return out;
  };
  chrome.tabs.remove = async id => {
    chrome.calls.push(['remove', id]);
    if (id === first.tabId) {
      await new Promise(resolve => {
        resolveRemove = resolve;
        controller.onDebuggerEvent({tabId: id}, 'Page.javascriptDialogOpening', {url: 'https://example.org/dirty', type: 'beforeunload'});
      });
    } else {
      chrome.tabsById.delete(id);
    }
  };
  await controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'leaseA'}));
  assert.ok(chrome.calls.some(x => x[0] === 'attach' && x[1].tabId === first.tabId));
  assert.ok(chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.handleJavaScriptDialog' && x[2].accept === true));
  assert.ok(!chrome.tabsById.has(first.tabId));

  // Already-open beforeunload dialog is accepted before tabs.remove.
  const second = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/already'}, {leaseId: 'leaseB'}));
  await new Promise(resolve => setImmediate(resolve));
  controller.onDebuggerEvent({tabId: second.tabId}, 'Page.javascriptDialogOpening', {url: 'https://example.org/already', type: 'beforeunload'});
  chrome.calls.length = 0;
  await controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'leaseB'}));
  assert.ok(chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.handleJavaScriptDialog' && x[2].accept === true));
  assert.ok(!chrome.tabsById.has(second.tabId));

  // Attach conflict still closes the agent-created tab.
  const third = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/conflict'}, {leaseId: 'leaseC'}));
  await new Promise(resolve => setImmediate(resolve));
  controller.attached.delete(third.tabId);
  chrome.debugger.attach = async () => { throw new Error('Another debugger is already attached'); };
  await controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'leaseC'}));
  assert.ok(!chrome.tabsById.has(third.tabId));
  assert.equal(controller.closingTabs.size, 0);
});

test('non-beforeunload dialogs and beforeunload outside explicit close are never auto-accepted', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome);
  const opened = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/page'}, {leaseId: 'leaseOpen'}));
  await new Promise(resolve => setImmediate(resolve));
  chrome.calls.length = 0;
  // Outside explicit close, beforeunload is recorded for caller handling, never auto-accepted.
  controller.onDebuggerEvent({tabId: opened.tabId}, 'Page.javascriptDialogOpening', {url: 'https://example.org/page', type: 'beforeunload'});
  assert.equal(controller.dialogs.get(opened.tabId)?.type, 'beforeunload');
  assert.ok(!chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.handleJavaScriptDialog'));

  // Even during close, confirm/alert dialogs are never auto-accepted.
  controller.dialogs.delete(opened.tabId);
  chrome.tabs.remove = async id => {
    controller.onDebuggerEvent({tabId: id}, 'Page.javascriptDialogOpening', {url: 'https://example.org/page', type: 'confirm'});
    chrome.tabsById.delete(id);
  };
  await controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'leaseOpen'}));
  assert.ok(!chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.handleJavaScriptDialog'));

  // User-owned tabs still reject release(close: true).
  await select(controller);
  await assert.rejects(controller.dispatch(request(controller, 'release', {close: true}, {leaseId: 'lease1'})), /existing_tab_preserved/);
  assert.equal(controller.closingTabs.size, 0);
  assert.ok(chrome.tabsById.has(10));
});

test('attach enables CDP focus emulation and active lifecycle without activating tabs, and re-applies lifecycle on navigation', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome);
  await select(controller);
  await controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  assert.ok(chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Emulation.setFocusEmulationEnabled' && x[2]?.enabled === true));
  assert.ok(chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.setWebLifecycleState' && x[2]?.state === 'active'));
  assert.equal(chrome.calls.some(x => x[0] === 'update'), false);

  // Top-level navigation re-applies active lifecycle; subframe navigation does not.
  chrome.calls.length = 0;
  controller.onDebuggerEvent({tabId: 10}, 'Page.frameNavigated', {frame: {id: 'child1', parentId: 'frame1'}});
  assert.equal(chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.setWebLifecycleState'), false);
  controller.onDebuggerEvent({tabId: 10}, 'Page.frameNavigated', {frame: {id: 'frame1'}});
  assert.ok(chrome.calls.some(x => x[0] === 'cdp' && x[1] === 'Page.setWebLifecycleState' && x[2]?.state === 'active'));

  // Unsupported wake commands on older Chrome versions do not fail attach or read.
  const chrome2 = mockChrome();
  const originalSend = chrome2.debugger.sendCommand;
  chrome2.debugger.sendCommand = async (target, method, params) => {
    if (method === 'Emulation.setFocusEmulationEnabled' || method === 'Page.setWebLifecycleState') {
      throw new Error('Method not found');
    }
    return originalSend(target, method, params);
  };
  const controller2 = await paired(chrome2);
  await select(controller2);
  const res = await controller2.dispatch(request(controller2, 'read', {}, {leaseId: 'lease1'}));
  assert.equal(res.tabId, 10);
});

test('open supports optional active: true while defaulting to background tabs and validating active', async () => {
  const chrome = mockChrome();
  const controller = await paired(chrome);
  await assert.rejects(
    controller.dispatch(request(controller, 'open', {url: 'https://example.org/bad', active: 'yes'}, {leaseId: 'lease-bad'})),
    /invalid_params/
  );
  assert.equal(chrome.calls.length, 0);

  const bg = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/bg'}, {leaseId: 'lease-bg'}));
  assert.equal(chrome.calls.find(x => x[0] === 'create' && x[1].url === 'https://example.org/bg')[1].active, false);
  assert.equal(chrome.tabsById.get(bg.tabId).active, false);

  const fg = await controller.dispatch(request(controller, 'open', {url: 'https://example.org/fg', active: true}, {leaseId: 'lease-fg'}));
  assert.equal(chrome.calls.find(x => x[0] === 'create' && x[1].url === 'https://example.org/fg')[1].active, true);
  assert.equal(chrome.tabsById.get(fg.tabId).active, true);
});

test('read and screenshot support optional activate: true before observing and validate activate', async () => {
  const chrome = mockChrome();
  chrome.tabsById.get(10).active = false;
  const controller = await paired(chrome);
  await select(controller);

  await assert.rejects(
    controller.dispatch(request(controller, 'read', {activate: 1}, {leaseId: 'lease1'})),
    /invalid_params/
  );
  assert.equal(chrome.calls.some(x => x[0] === 'update'), false);

  // Default read does not activate an inactive tab.
  await controller.dispatch(request(controller, 'read', {}, {leaseId: 'lease1'}));
  assert.equal(chrome.calls.some(x => x[0] === 'update'), false);

  // Explicit activate: true activates the tab before observing.
  chrome.calls.length = 0;
  await controller.dispatch(request(controller, 'read', {activate: true}, {leaseId: 'lease1'}));
  const updateIdx = chrome.calls.findIndex(x => x[0] === 'update' && x[1] === 10 && x[2]?.active === true);
  const evalIdx = chrome.calls.findIndex(x => x[0] === 'cdp' && x[1] === 'Runtime.evaluate' && pageFunction(x[2]?.expression) === 'observePage');
  assert.ok(updateIdx >= 0 && evalIdx > updateIdx);

  // Already-active tab does not call tabs.update again.
  chrome.calls.length = 0;
  await controller.dispatch(request(controller, 'read', {activate: true}, {leaseId: 'lease1'}));
  assert.equal(chrome.calls.some(x => x[0] === 'update'), false);

  // Screenshot with activate: true also activates an inactive tab before capture.
  chrome.tabsById.get(10).active = false;
  chrome.calls.length = 0;
  await controller.dispatch(request(controller, 'screenshot', {activate: true}, {leaseId: 'lease1'}));
  const shotUpdateIdx = chrome.calls.findIndex(x => x[0] === 'update' && x[1] === 10 && x[2]?.active === true);
  const shotIdx = chrome.calls.findIndex(x => x[0] === 'cdp' && x[1] === 'Page.captureScreenshot');
  assert.ok(shotUpdateIdx >= 0 && shotIdx > shotUpdateIdx);
});

test('observePage reports document visibilityState', () => {
  const prevDoc = globalThis.document;
  const prevNode = globalThis.Node;
  const prevNodeFilter = globalThis.NodeFilter;
  const prevLocation = globalThis.location;
  const prevStyle = globalThis.getComputedStyle;
  globalThis.Node = {ELEMENT_NODE: 1, TEXT_NODE: 3};
  globalThis.NodeFilter = {SHOW_ELEMENT: 1, SHOW_TEXT: 4};
  globalThis.location = {href: 'https://replay.dropbox.com/share/demo'};
  globalThis.getComputedStyle = () => ({display: 'block', visibility: 'visible'});
  globalThis.document = {
    title: 'Dropbox Replay', body: {}, visibilityState: 'hidden',
    createTreeWalker: () => ({nextNode: () => null}),
    querySelectorAll: () => [],
    getElementById: () => null
  };
  try {
    assert.equal(observePage({}).visibilityState, 'hidden');
    globalThis.document.visibilityState = 'visible';
    assert.equal(observePage({}).visibilityState, 'visible');
  } finally {
    globalThis.document = prevDoc;
    globalThis.Node = prevNode;
    globalThis.NodeFilter = prevNodeFilter;
    globalThis.location = prevLocation;
    globalThis.getComputedStyle = prevStyle;
    delete globalThis.__switchboard_page_v1__;
  }
});

test('manifest, locales and native host match app-identity.json', () => {
  const load = path => JSON.parse(readFileSync(new URL(path, import.meta.url), 'utf8'));
  const {display, stableIds} = load('../app-identity.json');
  const manifest = load('./manifest.json');
  assert.equal(manifest.name, '__MSG_extensionName__');
  assert.equal(manifest.action.default_title, '__MSG_appName__');
  for (const [language, extensionName] of [['en', display.extensionName], ['ru', display.extensionNameRu]]) {
    const messages = load(`./_locales/${language}/messages.json`);
    assert.equal(messages.appName.message, display.name, language);
    assert.equal(messages.extensionName.message, extensionName, language);
  }
  assert.equal(HOST, stableIds.nativeMessagingHost);
});
