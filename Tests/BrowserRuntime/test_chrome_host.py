import io
import base64
import hashlib
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch, Mock

import os as _os, sys as _sys
from pathlib import Path as _Path
_RUNTIME = _Path(_os.environ.get('BROWSER_RUNTIME_UNDER_TEST', _Path(__file__).resolve().parents[2] / 'BrowserRuntime')).resolve()
if str(_RUNTIME) not in _sys.path:
    _sys.path.insert(0, str(_RUNTIME))
from chrome_host import (ChromeHost, ChromeLaunchError, PROFILE_DISK_CACHE_LIMIT_BYTES,
                         chrome_command, cleanup_profile_bloat, is_blank_url, launch_command)


class ChromeHostTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.host = ChromeHost(self.temp.name)
        self.owner = dict(pid=123, port=9233, executable=ChromeHost.executables()[0],
                          profile=str(self.host.profile), birth='birth')

    def test_tab_inventory_and_close_use_only_verified_endpoint(self):
        class Response(io.BytesIO):
            status = 200
            def __enter__(self): return self
            def __exit__(self, *_): pass
        listing = [{'id': 'A' * 32, 'type': 'page', 'url': 'https://framer.com/'},
                   {'id': 'B' * 32, 'type': 'service_worker', 'url': 'https://framer.com/sw.js'}]
        opened = []
        def fake_open(url, timeout):
            opened.append(url)
            return Response(json.dumps(listing).encode() if url.endswith('/json/list') else b'Target is closing')
        with patch.object(self.host, 'endpoint', return_value='http://127.0.0.1:9233'), \
             patch.object(self.host.opener, 'open', side_effect=fake_open):
            self.assertEqual(self.host.page_targets(self.owner), {'A' * 32: 'https://framer.com/'})
            self.assertFalse(self.host.close_target(self.owner, '../json/new'))
            self.assertTrue(self.host.close_target(self.owner, 'A' * 32))
        self.assertEqual(opened, ['http://127.0.0.1:9233/json/list', 'http://127.0.0.1:9233/json/close/' + 'A' * 32])
        with patch.object(self.host, 'endpoint', return_value=None), patch.object(self.host.opener, 'open') as never:
            self.assertIsNone(self.host.page_targets(self.owner))
            self.assertFalse(self.host.close_target(self.owner, 'A' * 32))
        never.assert_not_called()

    def test_normal_launch(self):
        command = chrome_command(self.owner['executable'], self.host.profile, 9233)
        for forbidden in ('--enable-automation', '--disable-sync', '--use-mock-keychain', '--password-store=basic'):
            self.assertNotIn(forbidden, command)
        self.assertIn('--remote-debugging-port=9233', command)
        for required in ('--disable-background-networking', '--disable-component-update',
                         '--disable-breakpad', '--metrics-recording-only',
                         '--disable-backgrounding-occluded-windows',
                         '--disk-cache-size=' + str(PROFILE_DISK_CACHE_LIMIT_BYTES)):
            self.assertIn(required, command)
        with self.assertRaises(ValueError):
            chrome_command(self.owner['executable'], self.host.profile, 0)

    def test_launch_is_background_and_hidden_and_keeps_the_verified_command(self):
        executable = self.owner['executable']
        command = launch_command(executable, self.host.profile, 9233)
        self.assertEqual(command[:6], ['/usr/bin/open', '-g', '-j', '-n', '-a', str(Path(executable).parents[2])])
        self.assertEqual(command[6], '--args')
        self.assertEqual([executable] + command[7:], chrome_command(executable, self.host.profile, 9233))
        with self.assertRaises(ValueError):
            launch_command('/tmp/chrome', self.host.profile, 9233)

    def test_launch_reports_listener_pid_and_never_relaunches(self):
        import subprocess
        calls = []
        def fake_run(args, **_):
            calls.append(args[0])
            if args[0] == '/usr/bin/open':
                return subprocess.CompletedProcess(args, 0)
            return subprocess.CompletedProcess(args, 0, stdout='p' + ('' if calls.count('/usr/sbin/lsof') < 2 else '4321') + '\n')
        with patch('chrome_host.subprocess.run', side_effect=fake_run):
            self.assertEqual(self.host.launch(self.owner['executable'], 9233, threading.Event(), 5), 4321)
        self.assertEqual(calls.count('/usr/bin/open'), 1)
        with patch('chrome_host.subprocess.run', return_value=subprocess.CompletedProcess([], 1)) as run, \
             self.assertRaises(ChromeLaunchError):
            self.host.launch(self.owner['executable'], 9233, threading.Event(), 5)
        run.assert_called_once()

    def test_graceful_close_sends_one_masked_fixed_command_after_endpoint_recheck(self):
        owner = dict(self.owner, browserPath='/devtools/browser/fixture')
        key = base64.b64encode(b'k' * 16).decode()
        accept = base64.b64encode(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest())
        header = b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + b'\r\n\r\n'
        connection = Mock()
        connection.recv.side_effect = [header, b'']
        context = Mock()
        context.__enter__ = Mock(return_value=connection)
        context.__exit__ = Mock(return_value=False)
        with patch('chrome_host.os.urandom', side_effect=[b'k' * 16, b'mask']), patch('chrome_host.socket.create_connection', return_value=context) as connect, \
             patch.object(self.host, 'matches', return_value=True), patch.object(self.host, 'owns_listener', return_value=True):
            self.host.graceful_close(owner)
        connect.assert_called_once_with(('127.0.0.1', owner['port']), timeout=2)
        self.assertEqual(connection.sendall.call_count, 2)
        frame = connection.sendall.call_args.args[0]
        self.assertEqual(frame[0], 0x81)
        self.assertEqual(frame[1] & 0x80, 0x80)
        mask, encoded = frame[2:6], frame[6:]
        self.assertEqual(json.loads(bytes(b ^ mask[i % 4] for i, b in enumerate(encoded))), {'id': 1, 'method': 'Browser.close'})

    def test_graceful_close_rejects_bad_handshake_before_command(self):
        connection = Mock()
        connection.recv.return_value = b'HTTP/1.1 200 OK\r\n\r\n'
        context = Mock()
        context.__enter__ = Mock(return_value=connection)
        context.__exit__ = Mock(return_value=False)
        with patch('chrome_host.socket.create_connection', return_value=context):
            with self.assertRaises(ChromeLaunchError):
                self.host.graceful_close(dict(self.owner, browserPath='/devtools/browser/fixture'))
        self.assertEqual(connection.sendall.call_count, 1)

    def test_regular_chrome_and_legacy_profile_are_never_adopted(self):
        legacy = dict(self.owner, executable='/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
        self.assertFalse(self.host.matches(legacy))
        self.assertNotEqual(self.host.profile, self.host.root / 'profile')
        self.assertNotEqual(self.host.record, self.host.root / 'chrome-owner.json')
        self.assertTrue(all('Google Chrome for Testing.app' in p for p in self.host.executables()))

    def test_missing_testing_browser_does_not_fall_back_to_regular_chrome(self):
        with patch('chrome_host.os.access', return_value=False), patch.object(self.host, 'launch') as launch:
            with self.assertRaisesRegex(ChromeLaunchError, 'Chrome for Testing'):
                self.host.ensure()
        launch.assert_not_called()

    def test_process_identity_and_profile(self):
        command = ' '.join(chrome_command(self.owner['executable'], self.host.profile, 9233))
        with patch.object(self.host, 'process_field', side_effect=lambda pid, field: 'birth' if field == 'lstart' else command):
            self.assertTrue(self.host.matches(self.owner))
            self.assertFalse(self.host.matches(dict(self.owner, birth='reused pid')))
            self.assertFalse(self.host.matches(dict(self.owner, profile='/other/profile')))
            self.assertFalse(self.host.matches(dict(self.owner, executable='/other/chrome')))

    def test_listener_must_be_loopback_and_owned(self):
        with patch('chrome_host.subprocess.run') as run:
            for output, code, expected in [('p123\nn127.0.0.1:9233\n', 0, True),
                                           ('p123\nn*:9233\n', 0, False), ('', 1, False)]:
                run.return_value = Mock(stdout=output, returncode=code)
                self.assertEqual(self.host.owns_listener(123, 9233), expected)
            self.assertIn('123', run.call_args.args[0])

    def test_endpoint_identity(self):
        with patch.object(self.host, 'matches', return_value=True), patch.object(self.host, 'owns_listener', return_value=True):
            for endpoint, accepted in [('ws://127.0.0.1:9233/devtools/browser/one', True),
                                       ('ws://localhost:9233/devtools/browser/one', False),
                                       ('ws://127.0.0.1:9999/devtools/browser/one', False),
                                       ('ws://127.0.0.1:9233/devtools/browser/two', False)]:
                self.host.opener.open = Mock(return_value=io.BytesIO(json.dumps(dict(Browser='Chrome/1', webSocketDebuggerUrl=endpoint)).encode()))
                self.assertEqual(bool(self.host.endpoint(dict(self.owner, browserPath='/devtools/browser/one'))), accepted)

    def test_cancel_does_not_launch(self):
        event = threading.Event()
        event.set()
        with patch.object(self.host, 'launch') as launch, self.assertRaises(ChromeLaunchError):
            self.host.ensure(cancelled=event)
        launch.assert_not_called()

    def test_browser_limit_is_reported_with_stable_code_before_launch(self):
        environments = Path(self.temp.name) / 'environments'
        other = environments / 'other'
        other.mkdir(parents=True)
        (other / 'testing-chrome-owner.json').write_text(json.dumps(self.owner))
        host = ChromeHost(environments / 'run', max_browsers=1)
        host.root.mkdir()
        with patch.object(host, 'process_gone', return_value=False), patch.object(host, 'launch') as launch:
            with self.assertRaises(ChromeLaunchError) as raised:
                host.prepare_cookie_import()
        self.assertEqual(raised.exception.code, 'browser_limit')
        launch.assert_not_called()

    def test_blank_addresses_include_markers_and_fragments(self):
        for url in ('', ' ', None, 'about:blank', 'about:blank?app-browser-' + 'a' * 32, 'about:blank#blocked',
                    'chrome://newtab', 'chrome://newtab/', 'chrome://new-tab-page/?x#y'):
            self.assertTrue(is_blank_url(url), url)
        for url in ('https://a.test/?about:blank', 'about:blankish', 'about:settings', 'chrome://settings/', 'data:text/html,x'):
            self.assertFalse(is_blank_url(url), url)

    def test_limit_reclaims_only_a_blank_chrome_that_already_waits_for_its_quit(self):
        import fcntl
        for case in ('blank', 'page', 'not scheduled', 'unknown outcome', 'human', 'damaged catalog', 'busy', 'unconfirmed'):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                environments = Path(directory).resolve() / 'environments'
                other = environments / 'other'
                other.mkdir(parents=True)
                (other / 'testing-chrome-owner.json').write_text(json.dumps(self.owner))
                quit_record = other / 'idle-quit.json'
                quit_record.write_text(json.dumps({'state': 'kept' if case == 'not scheduled' else 'scheduled'}))
                if case == 'unknown outcome':
                    (other / 'executor-in-flight.json').write_text('{}')
                if case in ('human', 'damaged catalog'):
                    (environments.parent / 'profiles.json').write_text(
                        '{' if case == 'damaged catalog' else json.dumps({'profiles': {'other': {'state': 'human'}}}))
                host = ChromeHost(environments / 'run', max_browsers=1)
                host.root.mkdir()
                page = 'https://a.test/' if case == 'page' else 'about:blank#blocked'
                close = {'side_effect': ChromeLaunchError('unconfirmed')} if case == 'unconfirmed' else {'return_value': {'running': False}}
                with (other / 'operation.lock').open('a') as lock, \
                     patch.object(ChromeHost, 'process_gone', return_value=False), \
                     patch.object(ChromeHost, 'page_targets', return_value={'A' * 32: page}), \
                     patch.object(ChromeHost, 'control_owned', **close) as control, \
                     patch.object(host, 'ensure_owned', return_value='endpoint') as launch:
                    if case == 'busy':
                        fcntl.flock(lock, fcntl.LOCK_EX)
                    if case == 'blank':
                        self.assertEqual(host.ensure(), 'endpoint')
                        record = json.loads(quit_record.read_text())
                        self.assertEqual((record['state'], record['reason']), ('quit', 'reclaimed_for_limit'))
                    else:
                        with self.assertRaises(ChromeLaunchError) as raised:
                            host.ensure()
                        self.assertEqual(raised.exception.code, 'browser_limit')
                        launch.assert_not_called()
                self.assertEqual(control.call_count, 1 if case in ('blank', 'unconfirmed') else 0)

    def test_cookie_import_never_adopts_live_browser_or_retires_unknown_fence(self):
        self.host.persist(self.owner)
        fence = self.host.root / 'executor-in-flight.json'
        fence.write_text('{"state":"outcome_unknown"}')
        with patch.object(self.host, 'process_gone', return_value=False), patch.object(self.host, 'ensure') as launch:
            self.assertEqual(self.host.prepare_cookie_import(), {'code': 'destination_running'})
            launch.assert_not_called()
            self.assertTrue(fence.exists())
        self.host.record.unlink()
        with patch.object(self.host, 'ensure') as launch:
            self.assertEqual(self.host.prepare_cookie_import(), {'code': 'uncertain'})
            launch.assert_not_called()

    def test_cookie_import_retires_fence_only_after_confirmed_exit(self):
        self.host.persist(self.owner)
        fence = self.host.root / 'executor-in-flight.json'
        fence.write_text('{"state":"outcome_unknown"}')
        self.host.owner = dict(self.owner, browserPath='/devtools/browser/fixture')
        with patch.object(self.host, 'process_gone', return_value=True), patch.object(self.host, 'ensure', return_value='http://127.0.0.1:9233') as launch:
            self.assertEqual(self.host.prepare_cookie_import(), {'webSocketURL': 'ws://127.0.0.1:9233/devtools/browser/fixture'})
            self.assertEqual(launch.call_count, 1)
            self.assertFalse(fence.exists())

    def test_foreign_live_process_is_not_adopted(self):
        self.host.persist(self.owner)
        # Same start time (a reused PID within one second) but another command.
        with patch.object(self.host, 'process_field', side_effect=lambda pid, field: 'birth' if field == 'lstart' else 'foreign'), \
             patch.object(self.host, 'launch') as launch:
            with self.assertRaises(ChromeLaunchError):
                self.host.ensure()
            launch.assert_not_called()

    def test_reused_host_cannot_terminate_chrome(self):
        with patch('chrome_host.os.kill') as launch:
            self.host.close_created_for_test()
            launch.assert_not_called()

    def test_zombie_requires_same_birth_and_reused_pid_means_exit(self):
        with patch.object(self.host, 'process_field', side_effect=lambda pid, field: 'Z' if field == 'stat' else 'birth'):
            self.assertTrue(self.host.process_gone(self.owner))
        with patch.object(self.host, 'process_field', side_effect=lambda pid, field: 'S' if field == 'stat' else 'birth'):
            self.assertFalse(self.host.process_gone(self.owner))
            # Another process now holds the PID: the recorded Chrome is gone
            # and must not occupy a browser-limit slot.
            self.assertTrue(self.host.process_gone(dict(self.owner, birth='earlier')))
            self.assertFalse(self.host.process_gone(dict(self.owner, birth='')))
        with patch.object(self.host, 'process_field', side_effect=lambda pid, field: 'S' if field == 'stat' else None):
            self.assertFalse(self.host.process_gone(self.owner))
        with patch.object(self.host, 'process_field', return_value=None):
            self.assertTrue(self.host.process_gone(self.owner))

    def test_zombie_record_allows_one_fresh_launch(self):
        self.host.persist(self.owner)
        # The recorded PID is a zombie; the fresh Chrome (456) is alive.
        state = lambda pid, field: ('Z' if pid == 123 else 'S') if field == 'stat' else 'birth'
        with patch.object(self.host, 'process_field', side_effect=state), \
             patch('chrome_host.os.access', return_value=True), \
             patch('chrome_host.verify_chrome'), \
             patch.object(self.host, 'launch', return_value=456) as launch, \
             patch.object(self.host, 'endpoint', return_value='http://127.0.0.1:9999'), \
             patch.object(self.host, 'hide_created_browser', return_value=True) as hide:
            self.assertEqual(self.host.ensure(), 'http://127.0.0.1:9999')
        self.assertEqual(launch.call_count, 1)
        hide.assert_called_once_with(self.host.owner)
        self.assertEqual(self.host.owner['pid'], 456)

    def test_reattachment_preserves_user_visibility(self):
        self.host.persist(self.owner)
        with patch.object(self.host, 'process_gone', return_value=False), \
             patch.object(self.host, 'matches', return_value=True), \
             patch.object(self.host, 'endpoint', return_value='http://127.0.0.1:9233'), \
             patch.object(self.host, 'hide_created_browser') as hide:
            self.assertEqual(self.host.ensure(), 'http://127.0.0.1:9233')
        hide.assert_not_called()

    def test_hide_requires_verified_fresh_child(self):
        with patch('chrome_host.subprocess.run') as run:
            self.assertFalse(self.host.hide_created_browser(self.owner))
            self.host.child = Mock(pid=999)
            self.assertFalse(self.host.hide_created_browser(self.owner))
            self.host.child = Mock(pid=123)
            with patch.object(self.host, 'matches', return_value=False):
                self.assertFalse(self.host.hide_created_browser(self.owner))
        run.assert_not_called()

    def test_hide_timeout_is_not_retried(self):
        import subprocess
        self.host.child = Mock(pid=123)
        with patch.object(self.host, 'matches', return_value=True), \
             patch('chrome_host.subprocess.run', side_effect=subprocess.TimeoutExpired('osascript', 5)) as run, \
             patch('chrome_host.sys.stderr', new_callable=io.StringIO) as errors:
            self.assertFalse(self.host.hide_created_browser(self.owner))
            self.assertIn('still running', errors.getvalue())
        run.assert_called_once()

    def test_close_if_idle_quits_only_a_chrome_with_blank_tabs(self):
        self.host.record.parent.mkdir(parents=True, exist_ok=True)
        self.assertEqual(self.host.close_if_idle(), {'running': False})  # No record: never launches.
        self.host.persist(self.owner)
        with patch.object(ChromeHost, 'process_gone', return_value=True), \
             patch.object(ChromeHost, 'control_owned') as close:
            self.assertEqual(self.host.close_if_idle(), {'running': False})
        close.assert_not_called()
        with patch.object(ChromeHost, 'process_gone', return_value=False), \
             patch.object(ChromeHost, 'page_targets', return_value={'A' * 32: 'https://www.linkedin.com/feed/', 'B' * 32: 'about:blank'}), \
             patch.object(ChromeHost, 'control_owned') as close:
            self.assertEqual(self.host.close_if_idle(), {'running': True, 'kept': True})
        close.assert_not_called()
        with patch.object(ChromeHost, 'process_gone', return_value=False), \
             patch.object(ChromeHost, 'page_targets', return_value=None), \
             patch.object(ChromeHost, 'control_owned') as close:
            with self.assertRaises(ChromeLaunchError):
                self.host.close_if_idle()
        close.assert_not_called()
        with patch.object(ChromeHost, 'process_gone', return_value=False), \
             patch.object(ChromeHost, 'page_targets', return_value={'A' * 32: 'about:blank', 'B' * 32: 'chrome://newtab/'}), \
             patch.object(ChromeHost, 'control_owned', return_value={'running': False}) as close:
            self.assertEqual(self.host.close_if_idle(), {'running': False})
        close.assert_called_once_with(True)

    def test_process_gone_uses_single_ps_invocation(self):
        owner = dict(self.owner, birth='Sun Dec 20 11:00:00 2026')
        with patch('chrome_host.subprocess.run') as run:
            run.return_value = Mock(returncode=0, stdout='S   Sun Dec 20 11:00:00 2026\n')
            self.assertFalse(self.host.process_gone(owner))
            self.assertEqual(run.call_count, 1)
            self.assertEqual(run.call_args[0][0], ['/bin/ps', '-p', str(owner['pid']), '-o', 'stat=,lstart='])

            run.reset_mock()
            run.return_value = Mock(returncode=0, stdout='Z   Sun Dec 20 11:00:00 2026\n')
            self.assertTrue(self.host.process_gone(owner))
            self.assertEqual(run.call_count, 1)

            run.reset_mock()
            run.return_value = Mock(returncode=0, stdout='S   Sun Dec 20 12:00:00 2026\n')
            self.assertTrue(self.host.process_gone(owner))
            self.assertEqual(run.call_count, 1)

            run.reset_mock()
            run.return_value = Mock(returncode=1, stdout='')
            self.assertTrue(self.host.process_gone(owner))
            self.assertEqual(run.call_count, 1)

    def test_cleanup_profile_bloat_removes_transient_dirs_and_keeps_session_data(self):
        profile = self.host.profile
        (profile / 'BrowserMetrics').mkdir(parents=True)
        (profile / 'BrowserMetrics' / 'metrics.pma').write_bytes(b'0' * 128)
        (profile / 'Safe Browsing').mkdir(parents=True)
        (profile / 'GPUPersistentCache').mkdir(parents=True)
        (profile / 'Default' / 'Code Cache').mkdir(parents=True)
        (profile / 'Default' / 'GPUCache').mkdir(parents=True)
        cookies = profile / 'Default' / 'Cookies'
        cookies.write_bytes(b'session-cookie')
        local_storage = profile / 'Default' / 'Local Storage'
        local_storage.mkdir(parents=True)
        (local_storage / 'db').write_bytes(b'ls')
        outside = Path(self.temp.name) / 'outside-target'
        outside.mkdir()
        (outside / 'keep.txt').write_text('keep')
        (profile / 'Crashpad').symlink_to(outside)

        removed = cleanup_profile_bloat(profile)
        self.assertEqual(removed, 5)
        for gone in ('BrowserMetrics', 'Safe Browsing', 'GPUPersistentCache', 'Default/Code Cache', 'Default/GPUCache'):
            self.assertFalse((profile / gone).exists())
        self.assertEqual(cookies.read_bytes(), b'session-cookie')
        self.assertTrue((local_storage / 'db').exists())
        # Symlinks are never followed or deleted.
        self.assertTrue((profile / 'Crashpad').is_symlink())
        self.assertTrue((outside / 'keep.txt').exists())

    def test_control_close_cleans_profile_bloat_after_confirmed_exit(self):
        self.host.profile.mkdir(parents=True)
        (self.host.profile / 'BrowserMetrics').mkdir()
        (self.host.profile / 'Default').mkdir()
        (self.host.profile / 'Default' / 'Cookies').write_bytes(b'ok')
        self.host.persist(self.owner)
        with patch.object(self.host, 'process_gone', side_effect=[False, True]), \
             patch.object(self.host, 'endpoint', return_value='http://127.0.0.1:9233'), \
             patch.object(self.host, 'matches', return_value=True), \
             patch.object(self.host, 'graceful_close'):
            self.assertEqual(self.host.control_owned(True), {'running': False})
        self.assertFalse((self.host.profile / 'BrowserMetrics').exists())
        self.assertTrue((self.host.profile / 'Default' / 'Cookies').exists())
