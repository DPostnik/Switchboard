"""Parked tabs: a task tab that waits for the user (a CAPTCHA, a sign-in) while the agent works in another one.

`<browser root>/assist/<session>.json` belongs to this runtime: every write happens under the
environment's operation.lock. `<session>.app.json` belongs to the app: "Done", user activity and the
deadline. The app owns the clock and asks chrome_host.py to close a tab, so a tab never closes during
a tool call of another one. The agent may close a tab it no longer needs with action=close. This module never launches Chrome.
"""
import json
from pathlib import Path
import re
import time

SESSION = re.compile(r'[0-9a-f]{32}')
MAX_PARKED = 5
MAX_REASON = 300
MAX_WAIT = 80  # Codex and Claude abandon a tool call after 90 s.
KEEP_ENDED_SECONDS = 86_400
# Record states of a session whose tab an idle chat may lose: known outcome, not parked, not already closing.
OPEN_STATES = ('disconnected', 'opened', 'navigated', 'resumed', 'partial', 'page_complete', 'transition_pending',
               'cookies_imported_sign_in_unverified')


def folder(root):
    root = Path(root).resolve()
    return (root.parent.parent if root.parent.name == 'environments' else root) / 'assist'


def read(path):
    try:
        value = json.loads(path.read_text()) if path.stat().st_size <= 16_384 else None
    except (OSError, ValueError):
        return None
    return value if isinstance(value, dict) else None


def load(root, session):
    """The parked-tab entry of this environment, or None. A session of another chat is never returned."""
    if not isinstance(session, str) or not SESSION.fullmatch(session):
        return None
    entry = read(folder(root) / (session + '.json'))
    own = entry is not None and entry.get('session') == session and entry.get('environment') == Path(root).resolve().name
    return entry if own else None


def store(root, entry, **changes):
    from server import save
    entry.update(changes, updatedAt=time.time())
    directory = folder(root)
    directory.mkdir(mode=0o700, exist_ok=True)
    save(directory / (entry['session'] + '.json'), entry)
    return entry


def app_state(root, entry):
    """The app's answer to this parking. The same tab can be parked again: an answer to an earlier parking is ignored."""
    app = read(folder(root) / (entry['session'] + '.app.json')) or {}
    return app if app.get('parkId') == entry.get('parkId') else {}


def is_done(root, entry):
    return isinstance(app_state(root, entry).get('doneAt'), (int, float))


def entries(root):
    found = [load(root, path.stem) for path in sorted(folder(root).glob('*.json')) if SESSION.fullmatch(path.stem)]
    return sorted((e for e in found if e), key=lambda e: e.get('parkedAt', 0))


def purge(root, now=None):
    """Drop entries that ended long ago, of every chat: a routine run gets a new environment and never parks here again.

    A waiting or unconfirmed tab stays listed while its environment exists.
    """
    now = now or time.time()
    for path in folder(root).glob('*.json'):
        entry = read(path) if SESSION.fullmatch(path.stem) else None
        if entry is None or now - entry.get('updatedAt', now) <= KEEP_ENDED_SECONDS:
            continue
        if (entry.get('state') in ('resumed', 'expired', 'tab_closed', 'browser_exited', 'closed_by_agent')
                or not (Path(root).resolve().parent / str(entry.get('environment'))).is_dir()):
            for suffix in ('.json', '.app.json'):
                path.with_name(path.stem + suffix).unlink(missing_ok=True)


def view(root, entry):
    """What the agent sees. `waiting` turns into `done` when the user pressed Done in the app."""
    app = app_state(root, entry)
    state = 'done' if entry['state'] == 'waiting' and is_done(root, entry) else entry['state']
    result = {'session': entry['session'], 'site': entry.get('site'), 'reason': entry.get('reason'), 'state': state}
    if state in ('waiting', 'done') and isinstance(app.get('deadlineAt'), (int, float)):
        result['secondsLeft'] = max(0, round(app['deadlineAt'] - time.time()))
    return result


def observe(root, arguments, stopped):
    """browser_assist status and wait. Reads files only, so it never blocks the executor or the app's close."""
    from server import require, tr
    action, session, seconds = arguments.get('action'), arguments.get('session'), arguments.get('seconds', 60)
    require(not set(arguments) - {'action', 'session', 'seconds'}, 'invalid_arguments')
    require(isinstance(seconds, (int, float)) and not isinstance(seconds, bool) and 1 <= seconds <= MAX_WAIT, 'invalid_wait_seconds')
    require(session is None or load(root, session) is not None, tr(
        'Такой припаркованной вкладки у этого чата нет.', 'This chat has no such parked tab.'))

    def current():
        return [view(root, e) for e in ([load(root, session)] if session else entries(root)) if e]
    tabs = current()
    pending = {t['session'] for t in tabs if t['state'] == 'waiting'}
    deadline = time.monotonic() + seconds
    while (action == 'wait' and pending and not any(t['state'] == 'done' for t in tabs)
           and all(t['state'] == 'waiting' for t in tabs if t['session'] in pending) and time.monotonic() < deadline):
        if stopped.wait(min(1, max(0, deadline - time.monotonic()))):
            break
        tabs = current()
    states = {t['state'] for t in tabs}
    if 'done' in states:
        hint = tr('Пользователь закончил: освободи свою текущую вкладку (browser_close или park) и вызови action=resume с этой session.',
                  'The user finished: free your current tab (browser_close or park), then call action=resume with that session.')
    elif 'waiting' in states:
        hint = tr('Пользователь ещё не закончил. Закончи независимую работу и заверши запуск или ход, не ожидая в цикле action=wait: карточка останется в Switchboard. В обычный чат приложение напишет после «Готово».',
                  'The user has not finished. Finish independent work, then end the run or turn without looping action=wait: the card stays in Switchboard. The app messages an ordinary chat after Done.')
    else:
        hint = tr('Ждать нечего: открытых припаркованных вкладок нет.', 'Nothing to wait for: no parked tab is open.')
    return {'tabs': tabs, 'next': hint}


# MARK: app requests, called by chrome_host.py. All but `show` run under operation.lock.

def recorded_chrome(host):
    """The recorded Chrome of this environment, or None when it is gone."""
    owner = json.loads(host.record.read_text()) if host.record.exists() else None
    if owner is None or host.process_gone(owner):
        return None
    host.owner = owner
    return owner


def inventory(host):
    targets = host.page_targets(host.owner)
    if not isinstance(targets, dict):
        raise host.error('Не удалось проверить вкладки Chrome. Ничего не закрыто.',
                         'Could not inspect the Chrome tabs. Nothing was closed.')
    return targets


def close_targets(host, targets, seconds=2, keep=()):
    """One close request per tab, and per tab its site opened, except `keep`. Returns the `targets` that left the inventory."""
    from server import Browser
    opened = []
    for target in targets:
        browser = Browser(host.root)
        browser.chrome, browser.checkpoint = host, {'targetId': target}
        opened += browser.opened_tabs()
        browser.drop_cdp()
    closing = [t for t in dict.fromkeys(list(targets) + opened) if t not in keep]
    for target in closing:
        host.close_target(host.owner, target)
    deadline = time.monotonic() + seconds
    while True:
        left = host.page_targets(host.owner)
        if isinstance(left, dict) and not any(t in left for t in closing):
            return set(targets)
        if time.monotonic() >= deadline:
            return {t for t in targets if isinstance(left, dict) and t not in left}
        time.sleep(0.1)  # Only repeat the read.


def quit_if_idle(host):
    """Free the browser slot when only blank tabs are left. An unknown outcome keeps Chrome for review."""
    if (host.root / 'executor-in-flight.json').exists():
        return {'running': True, 'kept': True}
    try:
        return host.close_if_idle()
    except Exception as error:  # The tab result stands; the quit request is never repeated.
        return {'running': True, 'quitError': str(error)[:300]}


def end(root, entry, state):
    record_path = Path(root) / 'records' / (entry['session'] + '.json')
    record = read(record_path)
    if record is not None and record.get('state') == 'parked':
        from server import save
        save(record_path, {**record, 'state': 'closed', 'closedBy': 'assist_' + state})
    store(root, entry, state=state)
    return {'state': state}


def close_parked(host, session, expired):
    """Reconcile one parked tab with Chrome; with `expired` also close it. Never closes any other task's tab."""
    entry = load(host.root, session)
    if entry is None or entry['state'] != 'waiting':
        return {'state': entry['state'] if entry else 'missing'}
    if recorded_chrome(host) is None:
        return end(host.root, entry, 'browser_exited')
    if entry['targetId'] not in inventory(host):
        return {**end(host.root, entry, 'tab_closed'), **quit_if_idle(host)}
    if not expired:
        return {'state': 'waiting'}
    # Recorded before the request: a helper that dies here never sends a second one.
    store(host.root, entry, state='close_uncertain')
    closed = close_targets(host, [entry['targetId']])
    if not closed:
        return {'state': 'close_uncertain'}
    return {**end(host.root, entry, 'expired'), **quit_if_idle(host)}


def close_task_tabs(host):
    """Close the task tabs an idle chat left open. Parked tabs, unknown outcomes and tabs of a person stay."""
    from server import save
    if recorded_chrome(host) is None:
        return {'running': False}
    if (host.root / 'executor-in-flight.json').exists():
        return {'running': True, 'kept': True}
    targets, records = inventory(host), {}
    parked = {e['targetId'] for e in entries(host.root) if e['state'] == 'waiting'}
    for path in sorted((host.root / 'records').glob('*.json')):
        record = read(path) if SESSION.fullmatch(path.stem) else None
        if (record and record.get('state') in OPEN_STATES and record.get('outcomeUnknown') is not True
                and record.get('targetId') in targets and record['targetId'] not in parked):
            save(path, {**record, 'state': 'orphan_close_uncertain'})
            records[record['targetId']] = (path, record)
    if records:
        for target in close_targets(host, list(records), keep=parked):
            path, record = records[target]
            save(path, {**record, 'state': 'orphan_closed', 'outcomeUnknown': False})
    return quit_if_idle(host)


def show(host, session):
    """Select the parked tab inside its window. The app itself brings Chrome to the front."""
    entry = load(host.root, session)
    owner = recorded_chrome(host) if entry else None
    if owner is None or not host.activate_target(owner, entry['targetId']):
        raise host.error('Вкладка уже закрыта.', 'The tab is already closed.')
    return {'running': True, 'pid': owner['pid']}
