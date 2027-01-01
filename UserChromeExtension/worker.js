import {Controller} from './controller.js';
const controller = new Controller(chrome);
const ready = controller.initialize().then(() => controller.connect());
const connect = () => { void ready.then(() => controller.connect()); };
const ensureKeepalive = () => {
  void chrome.alarms.get('keepalive').then(alarm => {
    if (!alarm || alarm.periodInMinutes !== 0.5) return chrome.alarms.create('keepalive', {periodInMinutes: 0.5});
  });
};
// Runs on every worker start, which includes install and browser startup. Creating an alarm again would restart its period.
ensureKeepalive();
chrome.alarms.onAlarm.addListener(alarm => {
  if (alarm.name === 'reconnect') connect();
  if (alarm.name === 'keepalive') void ready.then(() => controller.heartbeat());
});
// Chrome activity is a free chance to recover a lost connection; connect() does nothing while connected.
for (const activity of [chrome.runtime.onInstalled, chrome.runtime.onStartup]) {
  activity?.addListener(() => { ensureKeepalive(); connect(); });
}
for (const activity of [chrome.windows?.onFocusChanged, chrome.tabs.onActivated, chrome.tabs.onCreated]) {
  activity?.addListener(connect);
}
chrome.debugger.onDetach.addListener(source => { if (source.tabId) void ready.then(() => controller.detach(source.tabId, true)); });
chrome.tabs.onUpdated.addListener((tabId, change) => {
  connect();
  controller.titleChanged(tabId, change.title);
});
chrome.tabs.onRemoved.addListener(tabId => { void ready.then(() => controller.detach(tabId)); });
chrome.debugger.onEvent.addListener((source, method, params) => controller.onDebuggerEvent(source, method, params));
chrome.runtime.onMessage.addListener((message, sender, reply) => {
  // Only our own popup can change pairing identity, release a tab, or stop execution.
  if (sender.id !== chrome.runtime.id || sender.url !== chrome.runtime.getURL('popup.html')) return false;
  void ready.then(async () => {
    if (message?.type === 'status') return controller.status();
    if (message?.type === 'stop') return controller.stop();
    if (message?.type === 'release-tab' && typeof message.leaseId === 'string' && message.leaseId.length <= 160) {
      return controller.releaseFromPopup(message.leaseId);
    }
    if (message?.type === 'connect') return controller.reconnect();
    if (message?.type === 'rename' && typeof message.name === 'string' && message.name.trim().length <= 80) {
      return controller.rename(message.name);
    }
    throw new Error('unsupported_popup_action');
  }).then(reply, error => reply({error: error.code || error.message}));
  return true;
});
