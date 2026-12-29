"""Real front ends + executor processes; fake Chrome never touches user state."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.dont_write_bytecode = True
RUNTIME = Path(os.environ.get('BROWSER_RUNTIME_UNDER_TEST', Path(__file__).resolve().parents[2] / 'BrowserRuntime')).resolve()
sys.path.insert(0, str(RUNTIME))
import server
import broker
from transport import StdioRPC


def serve_fake():
    pages = {}
    counter = [0]
    class FakeBrowser(server.Browser):
        def __init__(self, root, **kwargs):
            def rpc(name, arguments):
                with (Path(root) / 'dispatch.jsonl').open('a') as stream:
                    stream.write(json.dumps({'name': name, 'args': arguments,
                        'workspace': str(self.workspace), 'limit': self.max_browsers, 'phase': 'start'}) + '\n')
                if name == 'new_page':
                    counter[0] += 1
                    pages[counter[0]] = arguments['url']
                    text = str(counter[0]) + ': ' + arguments['url']
                elif name == 'navigate_page':
                    if 'hang' in arguments['url']:
                        self.stopped.wait(10)
                        raise TimeoutError('injected hung navigation')
                    pages[arguments['pageId']] = arguments['url']
                    text = 'navigated'
                elif name == 'evaluate_script':
                    text = '```json\n' + json.dumps({'url': pages[arguments['pageId']], 'readyState': 'complete'}) + '\n```'
                elif name == 'list_pages':
                    text = '## Pages\n' + '\n'.join(str(i) + ': ' + url for i, url in pages.items())
                elif name == 'close_page':
                    pages.pop(arguments['pageId'])
                    text = 'closed'
                elif name == 'click':
                    if arguments.get('uid') == 'wait-for-disconnect':
                        self.stopped.wait(10)
                    raise TimeoutError('injected lost response after dispatch')
                elif name == 'take_snapshot':
                    while (Path(root) / 'hold-snapshot').exists() and not self.stopped.wait(0.05):
                        pass
                    self.stopped.wait(0.2)
                    text = pages[arguments['pageId']]
                else:
                    text = 'ok'
                with (Path(root) / 'dispatch.jsonl').open('a') as stream:
                    stream.write(json.dumps({'name': name, 'phase': 'end'}) + '\n')
                return {'content': [{'type': 'text', 'text': text}]}
            super().__init__(root, rpc=rpc, **kwargs)

        def quit_idle_chrome(self, seconds=8, check_only=False):
            if check_only:
                return 'idle'
            with (Path(self.root) / 'dispatch.jsonl').open('a') as stream:
                stream.write(json.dumps({'name': 'quit_idle_chrome', 'phase': 'start'}) + '\n')
            return 'quit'
    executor = broker.Executor(Path(sys.argv[2]), browser_factory=FakeBrowser, installation_root=Path(sys.argv[2]))
    executor.stop_on_signals()
    executor.run()


class MultiClientTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.clients = []
        self.sequence = 0
        self.executor = None

    def tearDown(self):
        for client in self.clients:
            client.close()
        if self.executor and self.executor.poll() is None:
            self.executor.terminate()
            self.executor.wait(timeout=5)
        self.directory.cleanup()

    def start_executor(self, idle_quit='0.5'):
        self.executor = subprocess.Popen([sys.executable, '-B', str(Path(__file__).resolve()), '--serve-fake', str(self.root)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            env={**os.environ, 'SWITCHBOARD_BROWSER_IDLE_QUIT_SECONDS': idle_quit})
        deadline = time.monotonic() + 3
        # A killed executor leaves its socket file behind, so only an accepted connection proves readiness.
        while not self.accepts_connections():
            self.assertIsNone(self.executor.poll())
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.02)

    def accepts_connections(self):
        with socket.socket(socket.AF_UNIX) as probe:
            try:
                probe.connect(str(broker.endpoint(self.root)))
            except (FileNotFoundError, ConnectionRefusedError):
                return False
            return True

    def client(self, language='en', workspace=None, limit=2, lease=None):
        # Full role rights: these tests cover multi-client routing; the role gate has its own tests.
        command = [sys.executable, '-B', str(RUNTIME / 'server.py'), '--root', str(self.root), '--language', language,
                   '--max-browsers', str(limit), '--allow-eval', '--allow-upload', '--import-scope', 'any']
        if lease is not None:
            command += ['--profile-lease', lease]
        client = StdioRPC(command, cwd=str(workspace) if workspace else None).start()
        self.clients.append(client)
        info = client.initialize_mcp(expected_server_version=server.VERSION)
        self.assertEqual(len(info['tools']), 16)
        return client

    def call(self, client, tool, **arguments):
        if tool == 'browser_snapshot':
            arguments.setdefault('mode', 'interactive')
        self.sequence += 1
        return client.rpc('tools/call', {'name': tool, 'arguments': arguments}, str(self.sequence), time.monotonic_ns() + 8_000_000_000)

    def opened(self, client):
        result = self.call(client, 'browser_open', url='https://example.test/')
        self.assertFalse(result.get('isError'), result)
        return json.loads(result['content'][0]['text'])

    def trace(self):
        path = self.root / 'dispatch.jsonl'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def test_startup_consumes_exact_read_approval_without_replaying(self):
        fence = self.root / 'executor-in-flight.json'
        fence.write_text('{"client":7,"request":2,"state":"outcome_unknown"}')
        approval = {'schema': 1, 'confirmedTool': 'browser_snapshot',
            'reason': 'operator_confirmed_read_failure',
            'fenceSHA256': hashlib.sha256(fence.read_bytes()).hexdigest(),
            'fenceModifiedNS': fence.stat().st_mtime_ns}
        (self.root / 'approved-read-recovery.json').write_text(json.dumps(approval))
        self.start_executor()
        client = self.client()
        self.assertEqual(self.trace(), [])
        self.assertFalse(fence.exists())
        self.assertEqual(len(list((self.root / 'records').glob('read-recovery-*.json'))), 1)
        self.opened(client)
        self.assertEqual(sum(r['name'] == 'new_page' and r['phase'] == 'start' for r in self.trace()), 1)

    def test_catalogs_and_legacy_lock_in_both_languages(self):
        with (self.root / 'executor.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            for language in ('ru', 'en'):
                client = self.client(language)
                result = self.call(client, 'browser_open', url='https://example.test/')
                self.assertTrue(result['isError'])
                self.assertIn('Cmd+Q', result['content'][0]['text'])
                self.assertIn('Действие не отправлено' if language == 'ru' else 'No action was sent', result['content'][0]['text'])
                self.assertFalse((self.root / 'testing-profile').exists())

    def test_two_open_sessions_keep_tabs_tokens_and_workspaces_separate(self):
        self.start_executor()
        projects = [self.root / 'project-a', self.root / 'project-b']
        for path in projects:
            path.mkdir()
        a, b = [self.client(workspace=p) for p in projects]
        first, second = self.opened(a), self.opened(b)
        self.assertNotEqual(first['session'], second['session'])
        self.assertNotEqual(first['pageId'], second['pageId'])
        count = len(self.trace())
        self.assertTrue(self.call(b, 'browser_snapshot', session=first['session'])['isError'])
        self.assertEqual(len(self.trace()), count)
        for client, opened in [(a, first), (b, second), (a, first)]:
            self.assertFalse(self.call(client, 'browser_snapshot', session=opened['session']).get('isError'))
        closed = self.call(a, 'browser_close', session=first['session'])
        self.assertFalse(closed.get('isError'))
        # The other task still has a tab in the same Chrome, so it is not asked to quit.
        kept = json.loads(closed['content'][0]['text'])
        self.assertEqual((kept['browserQuit'], kept['keptReason']), ('kept', 'other_task'))
        self.assertIn('keptNote', kept)
        self.assertFalse(any(r['name'] == 'quit_idle_chrome' for r in self.trace()))
        self.assertFalse(self.call(b, 'browser_snapshot', session=second['session']).get('isError'))
        closed = self.call(b, 'browser_close', session=second['session'])
        # The idle Chrome quits after the grace period, not inside the close call.
        self.assertEqual(json.loads(closed['content'][0]['text'])['browserQuit'], 'scheduled')
        self.assertFalse(any(r['name'] == 'quit_idle_chrome' for r in self.trace()))
        deadline = time.monotonic() + 5
        while not any(r['name'] == 'quit_idle_chrome' for r in self.trace()):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.05)
        self.assertEqual(sum(r['name'] == 'quit_idle_chrome' for r in self.trace()), 1)
        navigation = [row for row in self.trace() if row['name'] == 'navigate_page' and row['phase'] == 'start'
                      and row['args']['url'] != 'about:blank']  # b's close released its tab as blank
        self.assertEqual([r['workspace'] for r in navigation], [str(p.resolve()) for p in projects])
        self.assertEqual([r['args']['pageId'] for r in navigation], [first['pageId'], second['pageId']])

    def test_open_within_grace_period_keeps_chrome_and_reuses_the_released_tab(self):
        self.start_executor()
        a = self.client()
        first = self.opened(a)
        closed = json.loads(self.call(a, 'browser_close', session=first['session'])['content'][0]['text'])
        self.assertEqual(closed['browserQuit'], 'scheduled')
        second = self.opened(a)
        self.assertEqual(second['pageId'], first['pageId'])
        time.sleep(1)
        self.assertFalse(any(r['name'] == 'quit_idle_chrome' for r in self.trace()))
        self.assertEqual(sum(r['name'] == 'new_page' and r['phase'] == 'start' for r in self.trace()), 1)

    def quits(self):
        return sum(r['name'] == 'quit_idle_chrome' for r in self.trace())

    def result(self, client, tool, **arguments):
        answer = self.call(client, tool, **arguments)
        self.assertFalse(answer.get('isError'), answer)
        return json.loads(answer['content'][0]['text'])

    def test_sigterm_within_grace_period_quits_chrome_before_the_app_kills_the_executor(self):
        self.start_executor(idle_quit='60')
        a = self.client()
        session = self.opened(a)['session']
        self.assertAlmostEqual((self.root / 'last-call').stat().st_mtime, time.time(), delta=2)  # Extends the app's limit.
        self.assertEqual(self.result(a, 'browser_close', session=session)['browserQuit'], 'scheduled')
        time.sleep(3.2)  # Past the accept loop's 3 s timeout: it now waits without one, as in a real chat.
        self.executor.terminate()
        self.executor.wait(timeout=2)  # ProcessSweeper.grace
        self.assertEqual(self.quits(), 1)
        self.assertEqual(json.loads((self.root / 'idle-quit.json').read_text())['state'], 'quit')

    def test_calls_after_close_do_not_cancel_the_quit_and_status_reports_it(self):
        self.start_executor(idle_quit='1')
        a = self.client()
        session = self.opened(a)['session']
        self.result(a, 'browser_close', session=session)
        pending = self.result(a, 'browser_status', session=session)['browserQuit']
        self.assertEqual(pending['state'], 'scheduled')
        self.assertIn('dueAt', pending)
        self.assertTrue(self.call(a, 'browser_status', session='0' * 32)['isError'])
        deadline = time.monotonic() + 5
        while self.result(a, 'browser_status', session=session)['browserQuit']['state'] != 'quit':
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.05)
        self.assertEqual(self.quits(), 1)
        self.assertNotIn('example.test', (self.root / 'idle-quit.json').read_text())

    def test_status_of_a_live_session_of_another_task_stays_private(self):
        self.start_executor()
        a, b = self.client(), self.client()
        session = self.opened(a)['session']
        self.assertTrue(self.call(b, 'browser_status', session=session)['isError'])

    def test_killed_executor_reports_the_lost_quit_and_close_is_accepted_again(self):
        self.start_executor(idle_quit='60')
        a = self.client()
        session = self.opened(a)['session']
        self.result(a, 'browser_close', session=session)
        self.executor.kill()
        self.executor.wait(timeout=3)
        self.start_executor()
        b = self.client()
        self.assertEqual(self.result(b, 'browser_status', session=session)['browserQuit']['state'], 'interrupted')
        self.assertEqual(self.quits(), 0)
        again = self.result(b, 'browser_close', session=session)
        # The fake has no recorded Chrome; with one the idle check schedules the quit again.
        self.assertEqual((again['alreadyClosed'], again['browserQuit']), (True, 'none'))

    def test_concurrent_calls_are_serialized(self):
        self.start_executor()
        clients = [self.client(), self.client()]
        sessions = [self.opened(c)['session'] for c in clients]
        barrier = threading.Barrier(3)
        errors = []
        def snapshot(index):
            try:
                barrier.wait()
                answer = self.call(clients[index], 'browser_snapshot', session=sessions[index])
                self.assertFalse(answer.get('isError'), answer)
            except Exception as error:
                errors.append(error)
        workers = [threading.Thread(target=snapshot, args=(i,)) for i in range(2)]
        for worker in workers:
            worker.start()
        barrier.wait()
        for worker in workers:
            worker.join(timeout=5)
            self.assertFalse(worker.is_alive())
        self.assertEqual(errors, [])
        phases = [row['phase'] for row in self.trace() if row['name'] == 'take_snapshot']
        self.assertEqual(phases, ['start', 'end', 'start', 'end'])

    def test_reconnecting_client_applies_new_limit_even_with_existing_executor(self):
        self.start_executor()
        for limit in (2, 4):
            self.opened(self.client(limit=limit))
        starts = [row for row in self.trace() if row['name'] == 'new_page' and row['phase'] == 'start']
        self.assertEqual([row['limit'] for row in starts], [2, 4])

    def test_disconnect_while_queued_never_dispatches_or_consumes_action_id(self):
        self.start_executor()
        a, b = self.client(), self.client()
        first, second = self.opened(a), self.opened(b)
        hold = self.root / 'hold-snapshot'
        hold.touch()
        errors = []
        def request(c, tool, arguments):
            try:
                self.call(c, tool, **arguments)
            except Exception as error:
                errors.append(error)
        active = threading.Thread(target=request, args=(a, 'browser_snapshot', {'session': first['session']}))
        active.start()
        deadline = time.monotonic() + 3
        while not any(row['name'] == 'take_snapshot' for row in self.trace()):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)
        queued = threading.Thread(target=request, args=(b, 'browser_action', {
            'session': second['session'], 'actionID': 'queued-action', 'expectedURL': 'https://example.test/',
            'name': 'click', 'arguments': {'uid': '1_1'}}))
        queued.start()
        time.sleep(0.1)
        b.close()
        hold.unlink()
        for worker in (active, queued):
            worker.join(timeout=3)
            self.assertFalse(worker.is_alive())
        self.assertFalse((self.root / 'records/action-queued-action.json').exists())
        self.assertFalse(any(row['name'] == 'click' for row in self.trace()))
        self.assertFalse(self.call(a, 'browser_snapshot', session=first['session']).get('isError'))

    def test_protocol_revision_and_duplicate_ids_fail_closed(self):
        self.start_executor()
        connection = socket.socket(socket.AF_UNIX)
        connection.connect(str(broker.endpoint(self.root)))
        wire = broker.Wire(connection)
        wire.send({'hello': broker.PROTOCOL, 'revision': 'other-build'})
        self.assertIn('error', wire.receive(time.monotonic() + 2))
        wire.close()
        connection = socket.socket(socket.AF_UNIX)
        connection.connect(str(broker.endpoint(self.root)))
        wire = broker.Wire(connection)
        try:
            wire.send({'hello': broker.PROTOCOL, 'revision': broker.revision(),
                       'workspace': str(self.root), 'language': 'en'})
            self.assertEqual(wire.receive(time.monotonic() + 2)['hello'], broker.PROTOCOL)
            request = {'id': 1, 'name': 'browser_open', 'arguments': {'url': 'https://example.test/'}}
            wire.send(request)
            self.assertIn('result', wire.receive(time.monotonic() + 2))
            wire.send(request)
            with self.assertRaises(EOFError):
                wire.receive(time.monotonic() + 2)
            self.assertEqual(sum(r['name'] == 'new_page' and r['phase'] == 'start' for r in self.trace()), 1)
        finally:
            wire.close()

    def test_unknown_fence_requires_confirmed_chrome_exit_and_keeps_action_records(self):
        executor = broker.Executor(self.root)
        executor.fence.write_text('{}')
        self.assertTrue(executor.quarantine())
        (self.root / 'testing-chrome-owner.json').write_text('{"pid":123}')
        record = self.root / 'action-evidence.json'
        record.write_text('{"state":"outcome_unknown"}')
        with patch('chrome_host.ChromeHost.process_gone', return_value=False):
            self.assertTrue(executor.quarantine())
        with patch('chrome_host.ChromeHost.process_gone', return_value=True):
            self.assertFalse(executor.quarantine())
        self.assertEqual(json.loads(record.read_text())['state'], 'outcome_unknown')

    def test_idle_disconnect_preserves_other_client_and_stops_unused_broker(self):
        self.start_executor()
        a, b = self.client(), self.client()
        first, second = self.opened(a), self.opened(b)
        a.close()
        self.assertFalse(self.call(b, 'browser_snapshot', session=second['session']).get('isError'))
        self.assertFalse(any(row['name'] == 'close_page' for row in self.trace()))
        b.close()
        self.executor.wait(timeout=5)
        self.assertEqual(self.executor.returncode, 0)
        self.assertFalse(broker.endpoint(self.root).exists())
        for opened in (first, second):
            record = json.loads((self.root / 'records' / (opened['session'] + '.json')).read_text())
            self.assertEqual(record['state'], 'disconnected')
        with (self.root / 'executor.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_lock_of_a_removed_environment_is_refused(self):
        """The app's cleanup deletes an environment while this process waits for its lock."""
        flock = fcntl.flock
        for name in ('operation.lock', 'executor.lock'):
            for recreated in (False, True):
                with self.subTest(name=name, recreated=recreated):
                    root = self.root / 'environments' / (name + str(recreated))
                    root.mkdir(parents=True)

                    def remove_then_lock(*arguments):
                        shutil.rmtree(root)
                        if recreated:
                            root.mkdir()
                            (root / name).touch()
                        flock(*arguments)
                    with patch.object(broker.fcntl, 'flock', side_effect=remove_then_lock):
                        with self.assertRaisesRegex(server.Rejected, 'was removed'):
                            with broker.environment_lock(root, name):
                                self.fail('dispatched in a removed environment')
        with broker.environment_lock(self.root, 'operation.lock'):
            with self.assertRaises(BlockingIOError):
                with broker.environment_lock(self.root, 'operation.lock', wait=False):
                    self.fail('locked twice')
        with broker.environment_lock(self.root, 'operation.lock', wait=False):
            pass

    def test_executor_of_a_removed_environment_never_listens_or_dispatches(self):
        def removed(root, name, wait=True):
            raise server.Rejected('was removed')
        executor = broker.Executor(self.root)
        with patch.object(broker, 'environment_lock', removed):
            with self.assertRaisesRegex(server.Rejected, 'was removed'):
                executor.run()
        self.assertIsNone(executor.listener)
        self.assertFalse(executor.path.exists())

        executor = broker.Executor(self.root)
        client = broker.Client(Mock(), Mock(failed=False, uncertain=False), 'en')
        client.wire.send.side_effect = lambda _: executor.stopped.set()
        executor.jobs.put((client, {'id': 1, 'name': 'browser_open', 'arguments': {}}))
        with patch.object(broker, 'environment_lock', removed), patch.object(server, 'dispatch') as dispatch:
            executor.run_jobs()
        dispatch.assert_not_called()
        self.assertIn('was removed', client.wire.send.call_args.args[0]['error'])

    def test_closing_a_parked_tab_or_the_browser_updates_the_idle_quit(self):
        close = {'name': 'browser_assist', 'arguments': {'action': 'close', 'session': 's'}}
        for message, result, live, expected in (
                (close, {'closed': True}, None, 'scheduled'),
                (close, {'closed': True}, 'own tab', 'kept'),
                (close, {'closed': True, 'browserQuit': 'none'}, None, 'none'),
                ({'name': 'browser_close', 'arguments': {'closeBrowser': True}}, {'closed': True, 'browserQuit': 'quit'}, None, 'quit')):
            with self.subTest(expected=expected):
                executor = broker.Executor(self.root)
                browser = Mock(failed=False, uncertain=False, workspace=None)
                browser.live_session.return_value = live
                browser.quit_idle_chrome.return_value = 'idle'
                browser.kept_reason.return_value = {'keptReason': 'other_task'}
                client = broker.Client(Mock(), browser, 'en')
                client.wire.send.side_effect = lambda _: executor.stopped.set()
                pending = executor.idle_quit = (time.monotonic() + 60, browser)
                executor.jobs.put((client, {'id': 1, **message}))
                with patch.object(server, 'dispatch', return_value=result):
                    executor.run_jobs()
                self.assertEqual(client.wire.send.call_args.args[0]['result']['browserQuit'], expected)
                self.assertEqual(json.loads((self.root / 'idle-quit.json').read_text())['state'], expected)
                self.assertFalse(executor.fence.exists())
                if expected in ('quit', 'none'):
                    self.assertIsNone(executor.idle_quit)
                elif expected == 'scheduled':
                    self.assertIsNot(executor.idle_quit, pending)

    def test_close_browser_waits_for_the_other_task_and_needs_no_session(self):
        self.start_executor()
        a, b = self.client(), self.client()
        self.opened(a)
        second = self.opened(b)
        refused = self.call(a, 'browser_close', closeBrowser=True)
        self.assertIn('Another task', refused['content'][0]['text'])
        self.assertFalse((self.root / 'executor-in-flight.json').exists())
        self.result(b, 'browser_close', session=second['session'])
        self.assertEqual(self.result(a, 'browser_close', closeBrowser=True)['browserQuit'], 'none')  # The fake has no Chrome.

    def test_unknown_action_fences_all_clients_and_survives_executor_restart(self):
        self.start_executor()
        a, b = self.client(), self.client()
        first, second = self.opened(a), self.opened(b)
        arguments = dict(session=first['session'], actionID='uncertain-action', expectedURL='https://example.test/', name='click', arguments={'uid': '1_1'})
        for _ in range(2):
            self.assertTrue(self.call(a, 'browser_action', **arguments)['isError'])
        count = len(self.trace())
        self.assertTrue(self.call(b, 'browser_snapshot', session=second['session'])['isError'])
        self.assertEqual(count, len(self.trace()))
        a.close(); b.close()
        self.executor.wait(timeout=5)
        self.start_executor()
        c = self.client()
        self.assertTrue(self.call(c, 'browser_open', url='https://example.test/')['isError'])
        self.assertEqual(count, len(self.trace()))
        self.assertEqual(sum(row['name'] == 'click' for row in self.trace()), 1)
        record = json.loads((self.root / 'records/action-uncertain-action.json').read_text())
        self.assertEqual(record['state'], 'outcome_unknown')

    def test_browser_close_recovers_from_unknown_action_without_restart(self):
        self.start_executor()
        a, b = self.client(), self.client()
        first, second = self.opened(a), self.opened(b)
        failed = self.call(a, 'browser_action', session=first['session'], actionID='lost-action',
                           expectedURL='https://example.test/', name='click', arguments={'uid': '1_1'})
        self.assertTrue(failed['isError'])
        fence = self.root / 'executor-in-flight.json'
        self.assertTrue(fence.exists())
        # The chat is fenced, but the front end is not dead: status and close still reach the executor.
        self.assertTrue(self.call(b, 'browser_snapshot', session=second['session'])['isError'])
        self.assertTrue(self.call(a, 'browser_open', url='https://example.test/')['isError'])
        status = self.call(a, 'browser_status', session=first['session'])
        self.assertTrue(status['isError'])
        self.assertNotIn('executor_stopped', status['content'][0]['text'])
        # Another task still works in this Chrome: the failed task cannot quit it yet.
        kept = self.call(a, 'browser_close', session=first['session'])
        self.assertTrue(kept['isError'])
        self.assertIn('another task', kept['content'][0]['text'])
        self.assertTrue(fence.exists())
        # The other task closes its own tab (its own Chrome, no replay), then the failed one quits Chrome.
        closed = json.loads(self.call(b, 'browser_close', session=second['session'])['content'][0]['text'])
        self.assertEqual((closed['closed'], closed['browserQuit']), (True, 'kept'))
        self.assertTrue(fence.exists())
        recovered = self.call(a, 'browser_close', session=first['session'])
        self.assertFalse(recovered.get('isError'), recovered)
        recovered = json.loads(recovered['content'][0]['text'])
        # The fake executor browser has no Chrome: nothing to quit, yet the fence retires.
        self.assertEqual((recovered['closed'], recovered['browserQuit'], recovered['outcomeUnknown']), (True, 'none', True))
        self.assertFalse(fence.exists())
        self.assertEqual(sum(row['name'] == 'click' for row in self.trace()), 1)
        self.assertEqual(json.loads((self.root / 'records/action-lost-action.json').read_text())['state'], 'outcome_unknown')
        self.opened(a)
        self.opened(b)
        # One of the two new tasks reuses the blank tab released by b's close.
        self.assertEqual(sum(r['name'] == 'new_page' and r['phase'] == 'start' for r in self.trace()), 3)

    def test_close_without_token_recovers_after_hung_open_was_aborted(self):
        self.start_executor()
        a = self.client()
        errors = []
        def hung_open():
            try:
                a.rpc('tools/call', {'name': 'browser_open', 'arguments': {'url': 'https://example.test/hang'}},
                      'hung', time.monotonic_ns() + 8_000_000_000)
            except Exception as error:
                errors.append(error)
        worker = threading.Thread(target=hung_open)
        worker.start()
        deadline = time.monotonic() + 3
        while not any(row['name'] == 'navigate_page' for row in self.trace()):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)
        # The agent's client aborts the silent call; the session token never reaches it.
        a.notify('notifications/cancelled', {'requestId': 'hung'})
        a.process.wait(timeout=3)
        worker.join(timeout=3)
        self.assertFalse(worker.is_alive())
        fence = self.root / 'executor-in-flight.json'
        self.assertTrue(fence.exists())
        c = self.client()
        refused = self.call(c, 'browser_open', url='https://example.test/')
        self.assertTrue(refused['isError'])
        self.assertIn('any session value', refused['content'][0]['text'])
        recovered = self.call(c, 'browser_close', session='')
        self.assertFalse(recovered.get('isError'), recovered)
        recovered = json.loads(recovered['content'][0]['text'])
        # The fake executor browser has no Chrome record: nothing to quit, yet the fence retires.
        self.assertEqual((recovered['closed'], recovered['browserQuit'], recovered['outcomeUnknown']), (True, 'none', True))
        self.assertFalse(fence.exists())
        self.opened(c)
        self.assertEqual(sum(row['name'] == 'navigate_page' and row['phase'] == 'start' for row in self.trace()), 2)

    def disconnect_in_flight(self, cancel=False, crash=False):
        self.start_executor()
        a, b = self.client(), self.client()
        first, second = self.opened(a), self.opened(b)
        errors = []
        def action():
            try:
                a.rpc('tools/call', {'name': 'browser_action', 'arguments': {
                    'session': first['session'], 'actionID': 'disconnect-action',
                    'expectedURL': 'https://example.test/', 'name': 'click',
                    'arguments': {'uid': 'wait-for-disconnect'}}}, 'active',
                    time.monotonic_ns() + 8_000_000_000)
            except Exception as error:
                errors.append(error)
        worker = threading.Thread(target=action)
        worker.start()
        deadline = time.monotonic() + 3
        while not any(row['name'] == 'click' for row in self.trace()):
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)
        if crash:
            self.executor.kill()
            self.executor.wait(timeout=3)
        elif cancel:
            a.notify('notifications/cancelled', {'requestId': 'active'})
            a.process.wait(timeout=3)
        else:
            a.close(grace_seconds=3)
        worker.join(timeout=3)
        self.assertFalse(worker.is_alive())
        if not crash:
            self.assertTrue(errors)
        self.assertTrue(self.call(b, 'browser_snapshot', session=second['session'])['isError'])
        self.assertEqual(sum(row['name'] == 'click' for row in self.trace()), 1)
        self.assertTrue((self.root / 'executor-in-flight.json').exists())
        self.assertEqual(json.loads((self.root / 'records/action-disconnect-action.json').read_text())['state'], 'outcome_unknown')

    def test_eof_during_action_never_replays(self):
        self.disconnect_in_flight()

    def test_active_cancellation_never_replays(self):
        self.disconnect_in_flight(cancel=True)

    def test_executor_crash_never_reconnects_or_replays_tool(self):
        self.disconnect_in_flight(crash=True)


if __name__ == '__main__':
    if '--serve-fake' in sys.argv:
        serve_fake()
    else:
        unittest.main()
