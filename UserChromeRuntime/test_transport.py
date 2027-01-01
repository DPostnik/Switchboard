"""Local-only transport tests. No user Chrome, account or app state access."""
import base64
import io
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
import server


class Fragmented(io.BytesIO):
    def read(self, count=-1):
        return super().read(min(count, 2))


class Frames(unittest.TestCase):
    def test_partial_reads_unicode(self):
        target = io.BytesIO()
        server.write_frame(target, {'value': 'Привет'})
        self.assertEqual(server.read_frame(Fragmented(target.getvalue())), {'value': 'Привет'})

    def test_short_raw_writes_preserve_exact_frame(self):
        class ShortWriter(io.BytesIO):
            def write(self, payload):
                return super().write(payload[:3])
        target = ShortWriter()
        value = {'value': 'Привет', 'payload': 'x' * 5000}
        server.write_frame(target, value)
        self.assertEqual(server.read_frame(io.BytesIO(target.getvalue())), value)
        self.assertEqual(len(target.getvalue()), 4 + struct.unpack('<I', target.getvalue()[:4])[0])

    def test_stalled_raw_write_fails_closed(self):
        class StalledWriter(io.BytesIO):
            def write(self, payload):
                return 0
        with self.assertRaisesRegex(server.Rejected, 'partial_frame_write'):
            server.write_frame(StalledWriter(), {'value': 'fixture'})

    def test_partial_frame_and_bounds(self):
        for payload in (b'\x05', struct.pack('<I', 8) + b'{}', struct.pack('<I', server.MAX_FRAME + 1), b'\0\0\0\0'):
            with self.subTest(payload=payload):
                with self.assertRaises(server.Rejected):
                    server.read_frame(io.BytesIO(payload))

    def test_invalid_object(self):
        with self.assertRaises(server.Rejected):
            server.read_frame(io.BytesIO(struct.pack('<I', 2) + b'[]'))

    def test_second_coordinator_cannot_mutate_live_state(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory).chmod(0o700)
            coordinator = server.Coordinator(directory, 'a' * 32, exclusive=True)
            coordinator.state['leases']['fixture'] = {'tabId': 5}
            coordinator.save()
            try:
                with self.assertRaises(BlockingIOError):
                    server.Coordinator(directory, 'a' * 32, exclusive=True)
                state = json.loads((Path(directory) / 'state.json').read_text())
                self.assertIn('fixture', state['leases'])
            finally:
                coordinator.database.close()
                coordinator.server_lock.close()

    def test_private_token_rejects_symlink_and_permissions(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'token'
            path.write_text('x' * 32)
            path.chmod(0o600)
            self.assertEqual(server.private_token(path), 'x' * 32)
            alias = path.with_name('alias')
            alias.symlink_to(path)
            with self.assertRaises(OSError):
                server.private_token(alias)
            path.chmod(0o644)
            with self.assertRaises(server.Rejected):
                server.private_token(path)


class CLI(unittest.TestCase):
    def test_mcp_isolated_launch_and_discovery(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'token'
            path.write_text('t' * 32)
            path.chmod(0o600)
            messages = [
                {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}},
                {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
                {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list', 'params': {}},
            ]
            process = subprocess.run([sys.executable, '-I', str(Path(server.__file__).resolve()), 'mcp',
                '--state-dir', directory, '--chat-id', 'chat', '--profile-id', 'profile', '--capability-file', str(path)],
                input=''.join(json.dumps(message) + '\n' for message in messages), text=True, capture_output=True, timeout=3)
            self.assertEqual(process.returncode, 0, process.stderr)
            replies = [json.loads(line) for line in process.stdout.splitlines()]
            self.assertEqual(len(replies), 2)
            self.assertEqual(replies[0]['result']['protocolVersion'], '2024-11-05')
            self.assertIn('switchboard_user_chrome_upload', replies[0]['result'].get('instructions', ''))
            names = [tool['name'] for tool in replies[1]['result']['tools']]
            self.assertEqual(set(names), {'switchboard_user_chrome_' + operation for operation in server.OPERATIONS})
            hints = {tool['name'][len('switchboard_user_chrome_'):]: tool['annotations'] for tool in replies[1]['result']['tools']}
            self.assertEqual({name for name, hint in hints.items() if hint['readOnlyHint']}, set(server.READONLY_OPERATIONS))
            self.assertTrue(all(hints[name]['destructiveHint'] for name in ('input', 'upload', 'release')))
            self.assertFalse(any(hints[name]['destructiveHint'] for name in server.READONLY_OPERATIONS))
            self.assertNotIn('t' * 32, process.stdout + process.stderr)

    def test_coordinator_cli_acknowledges_idle_shutdown_then_exits(self):
        with tempfile.TemporaryDirectory(prefix='uc-', dir='/tmp') as directory:
            root = Path(directory)
            root.chmod(0o700)
            (root / 'control-token').write_text('c' * 32)
            (root / 'control-token').chmod(0o600)
            process = subprocess.Popen([sys.executable, '-I', str(Path(server.__file__).resolve()), 'serve',
                '--state-dir', directory, '--extension-id', 'a' * 32], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                deadline = time.monotonic() + 2
                while True:
                    try:
                        status = server.call(root, {'type': 'status'})
                        break
                    except OSError:
                        self.assertLess(time.monotonic(), deadline)
                        time.sleep(0.01)
                self.assertEqual(status['runtimeRevision'], server.RUNTIME_REVISION)
                result = server.call(root, {'type': 'control', 'command': 'shutdown-if-idle', 'controlToken': 'c' * 32})
                self.assertTrue(result['shuttingDown'])
                process.wait(timeout=2)
                log = process.stderr.read()
                self.assertEqual(process.returncode, 0, log)
                self.assertEqual(json.loads(log), {'event': 'coordinator_started', 'revision': server.RUNTIME_REVISION})
                self.assertFalse((root / 'coordinator.sock').exists())
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=2)
                process.stdout.close()
                process.stderr.close()

    def test_native_cli_forwards_exact_frames(self):
        with tempfile.TemporaryDirectory(prefix='uc-', dir='/tmp') as directory:
            root = Path(directory)
            root.chmod(0o700)
            listener = socket.socket(socket.AF_UNIX)
            listener.bind(str(root / 'coordinator.sock'))
            listener.listen(1)
            received = []
            def host():
                connection, _ = listener.accept()
                with connection, connection.makefile('rwb', buffering=0) as stream:
                    received.append(server.read_frame(stream))
                    server.write_frame(stream, {'type': 'welcome', 'version': 1, 'paired': False})
            worker = threading.Thread(target=host)
            worker.start()
            process = subprocess.Popen([sys.executable, '-I', str(Path(server.__file__).resolve()), 'native',
                '--state-dir', directory, '--extension-id', 'a' * 32, 'chrome-extension://' + 'a' * 32 + '/'],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                server.write_frame(process.stdin, {'type': 'hello', 'version': 1, 'profileId': 'fixture'})
                response = server.read_frame(process.stdout)
                self.assertEqual(response, {'type': 'welcome', 'version': 1, 'paired': False})
                worker.join(2)
                self.assertFalse(worker.is_alive())
                self.assertEqual(received[0]['origin'], 'chrome-extension://' + 'a' * 32 + '/')
                self.assertEqual(received[0]['hello']['profileId'], 'fixture')
                process.wait(timeout=2)
                self.assertEqual(process.returncode, 0, process.stderr.read())
            finally:
                process.stdin.close()
                process.stdout.close()
                process.stderr.close()
                if process.poll() is None:
                    process.kill()
                    process.wait()
                listener.close()


class Transport(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.root.chmod(0o700)
        self.token = 'a' * 32
        (self.root / 'control-token').write_text(self.token)
        (self.root / 'control-token').chmod(0o600)
        self.coordinator = server.Coordinator(self.root, 'a' * 32)
        self.coordinator.log_stream = io.StringIO()
        self.coordinator.state['enabled'] = True
        self.coordinator.state['profiles']['profile'] = {'name': 'Fixture', 'pairingSecret': 'fixture-secret' }
        self.coordinator.state['selectedProfileId'] = 'profile'
        self.grant = self.control('grant', chatId='chat', projectRoot=str(self.root))
        self.client, self.remote = socket.socketpair()
        self.stream = self.remote.makefile('rwb', buffering=0)
        self.thread = threading.Thread(target=self.coordinator.client, args=(self.client,), daemon=True)
        self.thread.start()
        server.write_frame(self.stream, {'type': 'native', 'origin': 'chrome-extension://' + 'a' * 32 + '/',
            'hello': {'type': 'hello', 'version': 1, 'profileId': 'profile', 'profileName': 'Fixture', 'pairingCode': '123456', 'pairingSecret': 'fixture-secret'}})
        self.welcome = server.read_frame(self.stream)
        self.assertEqual(self.welcome.get('type'), 'welcome', self.welcome)

    def tearDown(self):
        try:
            self.remote.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self.stream.close()
        self.remote.close()
        self.thread.join(1)
        self.coordinator.database.close()
        self.temporary.cleanup()

    def control(self, command, **kwargs):
        return self.coordinator.control(dict(type='control', command=command, controlToken=self.token, **kwargs))

    def request(self, operation, identifier='action', **kwargs):
        return dict(type='execute', operation=operation, id=identifier, chatId='chat',
                    profileId='profile', capability=self.grant['capability'], params=kwargs)

    def execute_fake(self, request, result=None, disconnect=False):
        output = {}
        def run():
            try:
                output['result'] = self.coordinator.execute(request)
            except Exception as error:
                output['error'] = str(error)
        worker = threading.Thread(target=run)
        worker.start()
        wire = server.read_frame(self.stream)
        if disconnect:
            self.remote.shutdown(socket.SHUT_RDWR)
        else:
            server.write_frame(self.stream, {'type': 'response', 'id': wire['id'], 'result': result or {}})
        worker.join(2)
        self.assertFalse(worker.is_alive())
        return wire, output

    def test_rename_updates_live_and_saved_names_without_changing_authority(self):
        session = self.coordinator.links['profile']['sessionId']
        for paired in (True, False):
            if not paired:
                self.coordinator.state['profiles'].pop('profile')
            server.write_frame(self.stream, {'type': 'event', 'event': 'profileRenamed',
                                            'profileName': 'Даниил Посник'})
            deadline = time.monotonic() + 1
            while self.coordinator.links['profile']['profileName'] != 'Даниил Посник' and time.monotonic() < deadline:
                time.sleep(0.005)
            profile = self.coordinator.status()['profiles'][0]
            self.assertEqual(profile['name'], 'Даниил Посник')
            self.assertEqual(profile['paired'], paired)
            self.assertEqual(self.coordinator.links['profile']['sessionId'], session)
            if paired:
                saved = json.loads((self.root / 'state.json').read_text())
                self.assertEqual(saved['profiles']['profile']['name'], 'Даниил Посник')
            self.coordinator.links['profile']['profileName'] = 'Fixture'

    def test_code_lookup_is_unique_authenticated_and_does_not_pair(self):
        self.coordinator.links['profile']['paired'] = False
        self.coordinator.state['profiles'].pop('profile')
        before = json.dumps(self.coordinator.state, sort_keys=True)
        result = self.control('resolve-pairing-code', code='123456')
        self.assertEqual(result, dict(id='profile', name='Fixture', connected=True, paired=False))
        self.assertEqual(json.dumps(self.coordinator.state, sort_keys=True), before)
        for code in ('000000', '１２３４５６', '12345', None):
            with self.assertRaises(server.Rejected):
                self.control('resolve-pairing-code', code=code)
        with self.assertRaisesRegex(server.Rejected, 'control_denied'):
            self.coordinator.control(dict(command='resolve-pairing-code', controlToken='wrong', code='123456'))
        self.coordinator.links['other'] = dict(self.coordinator.links['profile'], pairingCode='999999')
        self.assertEqual(self.control('resolve-pairing-code', code='123456')['id'], 'profile')
        self.coordinator.links['other']['pairingCode'] = '123456'
        try:
            with self.assertRaisesRegex(server.Rejected, 'pairing_code_ambiguous'):
                self.control('resolve-pairing-code', code='123456')
        finally:
            self.coordinator.links.pop('other')
        self.coordinator.links['profile']['pairingCode'] = '654321'
        with self.assertRaisesRegex(server.Rejected, 'pairing_code_mismatch'):
            self.control('pair', profileId=result['id'], code='123456')
        self.assertNotIn('profile', self.coordinator.state['profiles'])

    def test_code_lookup_excludes_already_paired_profiles(self):
        with self.assertRaisesRegex(server.Rejected, 'pairing_code_mismatch'):
            self.control('resolve-pairing-code', code='123456')

    def test_grant_renewal_and_default_profile(self):
        renewed = self.control('grant', chatId='chat', projectRoot=str(self.root))
        self.assertEqual(renewed['capability'], self.grant['capability'])
        self.assertEqual(renewed['profileId'], 'profile')
        self.assertEqual(self.coordinator.status()['selectedProfileId'], 'profile')

    def test_select_profile_requires_pairing(self):
        with self.assertRaisesRegex(server.Rejected, 'profile_not_paired'):
            self.control('select-profile', profileId='unpaired')
        self.coordinator.state['profiles']['second'] = {'name': 'Second', 'pairingSecret': 'other-secret'}
        selected = self.control('select-profile', profileId='second')
        self.assertEqual(selected['selectedProfileId'], 'second')
        self.assertEqual(selected['runtimeRevision'], server.RUNTIME_REVISION)
        persisted = json.loads((self.root / 'state.json').read_text())
        self.assertEqual(persisted['selectedProfileId'], 'second')

    def test_shutdown_rejects_active_leases_and_pending_actions(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        with self.assertRaisesRegex(server.Rejected, 'coordinator_busy'):
            self.control('shutdown-if-idle')
        self.assertFalse(self.coordinator.shutting_down)
        self.coordinator.state['leases'].clear()
        self.coordinator.pending['fixture'] = {}
        with self.assertRaisesRegex(server.Rejected, 'coordinator_busy'):
            self.control('shutdown-if-idle')
        self.coordinator.pending.clear()
        result = self.control('shutdown-if-idle')
        self.assertTrue(result['shuttingDown'])
        with self.assertRaisesRegex(server.Rejected, 'shutting_down'):
            self.coordinator.execute(self.request('list', 'after-shutdown'))

    def test_grant_switch_revokes_previous_profile_lease(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        self.coordinator.state['profiles']['second'] = {'name': 'Second', 'pairingSecret': 'second-secret'}
        self.control('select-profile', profileId='second')
        grant = self.control('grant', chatId='chat', projectRoot=str(self.root))
        self.assertEqual(grant['profileId'], 'second')
        self.assertNotEqual(grant['capability'], self.grant['capability'])
        self.assertNotIn(output['result']['leaseId'], self.coordinator.state['leases'])
        self.assertEqual(server.read_frame(self.stream)['type'], 'revoke')

    def test_control_and_capability_fail_closed(self):
        with self.assertRaises(server.Rejected):
            self.coordinator.control({'controlToken': 'bad', 'command': 'grant'})
        request = self.request('list')
        request['capability'] = 'bad'
        with self.assertRaises(server.Rejected):
            self.coordinator.execute(request)
        self.control('set-enabled', enabled=False)
        with self.assertRaises(server.Rejected):
            self.coordinator.execute(self.request('list'))

    def test_exact_origin_and_version(self):
        for origin, version in [('chrome-extension://' + 'b' * 32 + '/', 1), ('chrome-extension://' + 'a' * 32 + '/', 2)]:
            with self.assertRaises(server.Rejected):
                self.coordinator.extension(None, {'origin': origin, 'hello': {'type': 'hello', 'version': version}})

    def test_paired_profile_requires_reconnect_secret(self):
        for proof in ('', 'wrong-proof'):
            with self.assertRaisesRegex(server.Rejected, 'pairing_proof_required'):
                self.coordinator.extension(None, {'origin': 'chrome-extension://' + 'a' * 32 + '/',
                    'hello': {'type': 'hello', 'version': 1, 'profileId': 'profile', 'pairingCode': '123456', 'pairingSecret': proof}})
        self.assertNotIn('pairingSecret', json.dumps(self.coordinator.status()))

    def test_approved_file_rejects_symlinks_and_oversize(self):
        fixture = self.root / 'target'
        fixture.write_bytes(b'x' * (server.MAX_UPLOAD_BYTES + 1))
        with self.assertRaisesRegex(server.Rejected, 'too_large'):
            server.approved_file(self.root, fixture)
        alias = self.root / 'alias'
        alias.symlink_to(fixture)
        with self.assertRaises(OSError):
            server.approved_file(self.root, alias)

    def test_lease_and_duplicate_action(self):
        wire, output = self.execute_fake(self.request('open', url='https://example.test'), {'tabId': 5})
        lease = output['result']['leaseId']
        self.assertEqual(wire['capability'], self.welcome['capability'])
        self.assertNotEqual(wire['capability'], self.grant['capability'])
        request = self.request('read', 'read-action')
        request['leaseId'] = lease
        wire, output = self.execute_fake(request, {'text': 'Fixture'})
        self.assertEqual(wire['params']['tabId'], 5)
        self.assertEqual(output['result']['text'], 'Fixture')
        with self.assertRaisesRegex(server.Rejected, 'already_dispatched'):
            self.coordinator.execute(request)
        with self.assertRaisesRegex(server.Rejected, 'extension_update_required'):
            self.coordinator.execute(self.request('select', 'select', tabId=5, userSelected=True))

    def test_tab_list_and_select_report_ownership_and_resume_the_lease(self):
        self.coordinator.links['profile']['revision'] = 3
        _, opened = self.execute_fake(self.request('open', 'open'), {'tabId': 5, 'title': 'Example'})
        lease = opened['result']['leaseId']
        other = self.control('grant', chatId='other-chat', projectRoot=str(self.root))
        tabs = [{'tabId': 5, 'leased': False}, {'tabId': 6, 'leased': True}]

        _, mine = self.execute_fake(self.request('list', 'my-list'), {'tabs': tabs})
        self.assertEqual(mine['result']['tabs'], [
            {'tabId': 5, 'leased': True, 'ownership': 'this_chat', 'leaseId': lease},
            {'tabId': 6, 'leased': False, 'ownership': 'available'}])
        other_request = dict(self.request('list', 'their-list'), chatId='other-chat', capability=other['capability'])
        _, theirs = self.execute_fake(other_request, {'tabs': tabs})
        self.assertEqual(theirs['result']['tabs'][0], {
            'tabId': 5, 'leased': True, 'ownership': 'other_chat', 'ownerChatId': 'chat'})
        with self.assertRaisesRegex(server.Rejected, '^tab_leased_by_another_chat:chat$'):
            self.coordinator.execute(dict(other_request, operation='select', id='other-select',
                                          params={'tabId': 5, 'userSelected': True}))
        with self.assertRaisesRegex(server.Rejected, 'explicit_tab_selection_required'):
            self.coordinator.execute(self.request('select', 'unowned', tabId=6))

        wire, resumed = self.execute_fake(self.request('select', 'resume', tabId=5),
                                          {'tabId': 5, 'leaseId': lease, 'resumed': True})
        self.assertEqual(wire['leaseId'], lease)
        self.assertEqual(resumed['result']['leaseId'], lease)
        self.assertEqual(self.coordinator.status()['leaseCount'], 1)
        public_status = json.dumps(self.coordinator.execute(self.request('status')))
        self.assertNotIn('leases', public_status)
        self.assertNotIn(lease, public_status)

    def test_app_release_fences_one_lease_and_preserves_the_grant(self):
        self.coordinator.links['profile']['revision'] = 3
        _, first = self.execute_fake(self.request('open', 'first'), {'tabId': 5, 'title': 'Example'})
        _, second = self.execute_fake(self.request('open', 'second'), {'tabId': 6})
        lease = first['result']['leaseId']
        retained = second['result']['leaseId']
        inventory = self.control('list-leases')['leases']
        self.assertEqual(inventory[0], {'leaseId': lease, 'chatId': 'chat', 'profileId': 'profile',
                                       'profileName': 'Fixture', 'tabId': 5, 'title': 'Example', 'operation': None})
        for command in ('list-leases', 'release-lease'):
            with self.assertRaisesRegex(server.Rejected, 'control_denied'):
                self.coordinator.control({'command': command, 'controlToken': self.grant['capability'], 'leaseId': lease})
            with self.assertRaisesRegex(server.Rejected, 'operation_denied'):
                self.coordinator.execute(dict(self.request(command), leaseId=lease))

        outcome = {}
        def release():
            try:
                outcome['value'] = self.control('release-lease', leaseId=lease)
            except Exception as error:
                outcome['error'] = str(error)
        worker = threading.Thread(target=release, daemon=True)
        worker.start()
        wire = server.read_frame(self.stream)
        self.assertEqual(wire['type'], 'release-lease')
        self.assertEqual(wire['leaseId'], lease)
        self.assertEqual(wire['params'], {})
        self.assertEqual(self.control('list-leases')['leases'][0]['operation'], 'release-lease')
        with self.assertRaisesRegex(server.Rejected, 'tab_release_pending'):
            self.coordinator.execute(dict(self.request('read', 'blocked-read'), leaseId=lease))
        with self.assertRaisesRegex(server.Rejected, 'tab_release_pending'):
            self.control('release-lease', leaseId=lease)
        _, still_readable = self.execute_fake(dict(self.request('read', 'retained-read'), leaseId=retained), {'text': 'kept'})
        self.assertEqual(still_readable['result']['text'], 'kept')
        result = {'released': True, 'closed': False}
        server.write_frame(self.stream, {'type': 'response', 'id': wire['id'], 'result': result})
        worker.join(2)
        self.assertFalse(worker.is_alive())
        self.assertEqual(outcome, {'value': result})
        self.assertEqual(self.coordinator.state['grants']['chat'], self.grant)

        _, selected = self.execute_fake(self.request('select', 'reacquire', tabId=5, userSelected=True), {'tabId': 5})
        replacement = selected['result']['leaseId']
        self.assertNotEqual(replacement, lease)
        server.write_frame(self.stream, {'type': 'event', 'event': 'detached',
                                        'profileId': 'profile', 'tabId': 5, 'leaseId': lease})
        self.execute_fake(self.request('list', 'after-late-detach'), {'tabs': []})
        self.assertEqual(set(self.coordinator.state['leases']), {retained, replacement})

    def test_newer_input_arguments_require_a_reloaded_extension(self):
        _, output = self.execute_fake(self.request('open', url='https://example.test'), {'tabId': 5})
        lease = output['result']['leaseId']
        self.assertEqual(self.coordinator.links['profile']['revision'], 1)
        newer = [('input', {'action': 'click', 'x': 10, 'y': 20}), ('input', {'action': 'triple_click', 'ref': 'ref_1'}),
                 ('input', {'action': 'type', 'text': 'a'}), ('input', {'action': 'key', 'key': 'cmd+a', 'ref': 'ref_1'}),
                 ('input', {'action': 'click', 'ref': 'ref_1', 'frameId': 'child'}), ('screenshot', {'clip': {'x': 0, 'y': 0, 'width': 1, 'height': 1}}),
                 ('read', {'waitSeconds': 1})]
        for index, (operation, params) in enumerate(newer):
            request = self.request(operation, 'newer-%d' % index, **params)
            request['leaseId'] = lease
            with self.assertRaisesRegex(server.Rejected, 'extension_update_required'):
                self.coordinator.execute(request)
        # Refused before the journal: the same action ID still dispatches after the reload.
        self.coordinator.links['profile']['revision'] = 2
        request = self.request('input', 'newer-0', action='click', x=10, y=20)
        request['leaseId'] = lease
        wire, output = self.execute_fake(request, {'performed': 'click'})
        self.assertEqual(wire['params']['x'], 10)
        self.assertEqual(output['result']['performed'], 'click')
        self.assertEqual(server.required_revision('input', {'action': 'click', 'ref': 'ref_1'}), 1)
        self.assertEqual(server.required_revision('input', {'action': 'key', 'key': 'Enter', 'ref': 'ref_1'}), 1)

    def test_screenshot_metadata_reaches_the_model_beside_the_image(self):
        schema = server.tool_schema('input')['inputSchema']['properties']['params']['properties']
        self.assertIn('triple_click', schema['action']['enum'])
        self.assertNotIn('hover', schema['action']['enum'])
        for field in ('x', 'y', 'value', 'checked'):
            self.assertIn(field, schema)
        self.assertIn('clip', server.tool_schema('screenshot')['inputSchema']['properties']['params']['properties'])
        self.assertTrue(server.tool_schema('screenshot')['annotations']['readOnlyHint'])
        upload_schema = server.tool_schema('upload')['inputSchema']['properties']['params']['properties']
        for field in ('ref', 'x', 'y', 'paths'):
            self.assertIn(field, upload_schema)

    def test_upload_requires_project_path_and_bounded_file(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        lease = output['result']['leaseId']
        request = self.request('upload', 'upload', paths=['/etc/passwd'])
        request['leaseId'] = lease
        with self.assertRaisesRegex(server.Rejected, 'outside_project'):
            self.coordinator.execute(request)
        fixture = self.root / 'fixture.txt'
        fixture.write_text('hello')
        request['params']['paths'] = [str(fixture)]
        wire, output = self.execute_fake(request)
        self.assertNotIn('paths', wire['params'])
        self.assertEqual(wire['params']['files'][0]['base64'], 'aGVsbG8=')

    def test_chunked_upload_requires_revision_4_stages_chunks_and_journals_once(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        lease = output['result']['leaseId']
        large = self.root / 'portfolio.pdf'
        payload = b'%PDF-1.4\n' + b'A' * 600000
        large.write_bytes(payload)
        req = self.request('upload', 'chunk-up-1', ref='ref_5', expectedURL='https://example.test/', documentToken='doc1', paths=[str(large)])
        req['leaseId'] = lease
        # Older extensions reject >512 KiB and x,y uploads before journaling, so the same action ID works after reload.
        with self.assertRaisesRegex(server.Rejected, 'extension_update_required'):
            self.coordinator.execute(req)
        coord_req = self.request('upload', 'coord-up-1', x=10, y=20, expectedURL='https://example.test/', documentToken='doc1', paths=[str(large)])
        coord_req['leaseId'] = lease
        with self.assertRaisesRegex(server.Rejected, 'extension_update_required'):
            self.coordinator.execute(coord_req)
        self.assertEqual(self.coordinator.database.execute('SELECT count(*) FROM actions WHERE id IN (?,?)', ('chunk-up-1', 'coord-up-1')).fetchone()[0], 0)

        self.coordinator.links['profile']['revision'] = 4
        frames = []
        result = {}
        def run():
            try:
                result['value'] = self.coordinator.execute(req)
            except Exception as err:
                result['error'] = str(err)
        worker = threading.Thread(target=run)
        worker.start()
        for _ in range(2):
            chunk = server.read_frame(self.stream)
            frames.append(chunk)
            self.assertEqual(chunk['type'], 'upload-chunk')
            self.assertEqual(chunk['totalChunks'], 2)
            server.write_frame(self.stream, {'type': 'response', 'id': chunk['id'], 'result': {'staged': True}})
        final = server.read_frame(self.stream)
        self.assertEqual(final['type'], 'request')
        self.assertEqual(final['operation'], 'upload')
        self.assertEqual(final['params']['uploadId'], frames[0]['uploadId'])
        self.assertNotIn('files', final['params'])
        self.assertNotIn('paths', final['params'])
        reassembled = b''.join(base64.b64decode(frame['base64']) for frame in frames)
        self.assertEqual(reassembled, payload)
        server.write_frame(self.stream, {'type': 'response', 'id': final['id'], 'result': {'uploaded': 1, 'method': 'chooser'}})
        worker.join(2)
        self.assertEqual(result, {'value': {'uploaded': 1, 'method': 'chooser'}})
        # Only the final upload mutation is recorded in the action journal, never the chunk frames.
        rows = self.coordinator.database.execute('SELECT id, operation, state FROM actions WHERE operation IN (?,?)', ('upload', 'upload-chunk')).fetchall()
        self.assertEqual(rows, [(server.scoped_action_id('chat', 'chunk-up-1'), 'upload', 'completed')])

    def test_extension_error_detail_propagates_without_losing_code(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        lease = output['result']['leaseId']
        req = self.request('upload', 'err-up-1', ref='ref_5', expectedURL='https://example.test/', documentToken='doc1', paths=[str(self.root / 'f.txt')])
        (self.root / 'f.txt').write_text('hi')
        req['leaseId'] = lease
        result = {}
        def run():
            try:
                self.coordinator.execute(req)
            except server.Rejected as err:
                result['error'] = str(err)
        worker = threading.Thread(target=run)
        worker.start()
        wire = server.read_frame(self.stream)
        server.write_frame(self.stream, {'type': 'response', 'id': wire['id'], 'error': {
            'code': 'no_file_chooser_opened',
            'message': 'no_file_chooser_opened: the click was sent, but no file chooser opened'
        }})
        worker.join(2)
        self.assertIn('no_file_chooser_opened', result['error'])
        self.assertIn('no file chooser opened', result['error'])

    def test_unknown_outcome_is_durable_and_never_replayed(self):
        wire, output = self.execute_fake(self.request('open'), disconnect=True)
        self.assertEqual(output['error'], 'unknown_outcome_do_not_replay')
        row = self.coordinator.database.execute('SELECT state FROM actions WHERE id=?', (server.scoped_action_id('chat', 'action'),)).fetchone()
        self.assertEqual(row[0], 'unknown')

    def test_disconnect_clears_unusable_session_leases(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        self.assertIn(output['result']['leaseId'], self.coordinator.state['leases'])
        self.remote.shutdown(socket.SHUT_RDWR)
        self.thread.join(1)
        self.assertEqual(self.coordinator.state['leases'], {})

    def disconnect(self):
        self.remote.shutdown(socket.SHUT_RDWR)
        self.thread.join(1)
        self.assertNotIn('profile', self.coordinator.links)

    def execute_while_disconnected(self, operation):
        output = {}
        def run():
            try:
                output['result'] = self.coordinator.execute(self.request(operation))
            except server.Rejected as error:
                output['error'] = str(error)
        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        worker.join(0.1)
        self.assertTrue(worker.is_alive(), output)
        return worker, output

    def test_action_waits_for_the_extension_to_reconnect_and_is_sent_once(self):
        self.disconnect()
        worker, output = self.execute_while_disconnected('open')
        self.assertEqual(self.coordinator.database.execute('SELECT count(*) FROM actions').fetchone()[0], 0)
        client, remote = socket.socketpair()
        thread = threading.Thread(target=self.coordinator.client, args=(client,), daemon=True)
        thread.start()
        with remote, remote.makefile('rwb', buffering=0) as stream:
            server.write_frame(stream, {'type': 'native', 'origin': 'chrome-extension://' + 'a' * 32 + '/',
                'hello': {'type': 'hello', 'version': 1, 'profileId': 'profile', 'profileName': 'Fixture', 'pairingCode': '123456', 'pairingSecret': 'fixture-secret'}})
            self.assertEqual(server.read_frame(stream)['type'], 'welcome')
            wire = server.read_frame(stream)
            self.assertEqual(wire['operation'], 'open')
            server.write_frame(stream, {'type': 'response', 'id': wire['id'], 'result': {'tabId': 5}})
            worker.join(2)
            self.assertEqual(output['result']['tabId'], 5)
            remote.shutdown(socket.SHUT_RDWR)
            thread.join(1)

    def test_status_waits_for_reconnect_but_the_app_status_does_not(self):
        self.disconnect()
        self.execute_while_disconnected('status')
        self.assertFalse(self.coordinator.status()['profiles'][0]['connected'])

    def test_grant_revoked_while_waiting_is_refused(self):
        self.disconnect()
        with unittest.mock.patch.object(server, 'RECONNECT_SECONDS', 0.4):
            worker, output = self.execute_while_disconnected('open')
            self.control('revoke', chatId='chat')
            worker.join(2)
        self.assertEqual(output['error'], 'chat_permission_revoked')

    def test_a_lost_permission_ends_the_reconnect_wait_at_once(self):
        self.assertEqual(server.RECONNECT_SECONDS, 40)
        self.disconnect()
        for command, arguments, error in (('revoke', {'chatId': 'chat'}, 'chat_permission_revoked'),
                                          ('set-enabled', {'enabled': False}, 'user_chrome_disabled'),
                                          ('shutdown-if-idle', {}, 'coordinator_shutting_down')):
            with self.subTest(command=command):
                self.coordinator.state['enabled'] = True
                self.grant = self.control('grant', chatId='chat', projectRoot=str(self.root))
                worker, output = self.execute_while_disconnected('open')
                started = time.monotonic()
                self.control(command, **arguments)
                worker.join(1)
                self.assertFalse(worker.is_alive())
                self.assertLess(time.monotonic() - started, 1)
                self.assertEqual(output, {'error': error})

    def test_another_chats_revoke_does_not_end_the_wait(self):
        self.control('grant', chatId='other', projectRoot=str(self.root))
        self.disconnect()
        worker, _ = self.execute_while_disconnected('open')
        self.control('revoke', chatId='other')
        worker.join(0.1)
        self.assertTrue(worker.is_alive())
        self.control('revoke', chatId='chat')
        worker.join(1)
        self.assertFalse(worker.is_alive())

    def chunked_upload(self, **fields):
        """An 11-chunk upload in flight; returns the client's end of its connection."""
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        self.coordinator.links['profile']['revision'] = 4
        large = self.root / 'large.bin'
        large.write_bytes(b'A' * (10 * server.UPLOAD_CHUNK_BYTES + 1))
        request = {**self.request('upload', 'large', ref='r', expectedURL='https://example.test/', documentToken='d', paths=[str(large)]),
                   'leaseId': output['result']['leaseId'], **fields}
        coordinator_end, client_end = socket.socketpair()
        self.addCleanup(client_end.close)
        threading.Thread(target=self.coordinator.client, args=(coordinator_end,), daemon=True).start()
        return request, client_end

    def answer_upload(self, delay=0.0):
        """The extension's side: answers every frame, then returns the operations it saw."""
        seen = []
        while not seen or seen[-1] != 'upload':
            frame = server.read_frame(self.stream)
            seen.append(frame.get('operation') or frame['type'])
            time.sleep(delay)
            server.write_frame(self.stream, {'type': 'response', 'id': frame['id'], 'result': {'uploaded': 1}})
        return seen

    def test_each_upload_chunk_restarts_the_client_deadline(self):
        request, client_end = self.chunked_upload()
        client_end.settimeout(0.5)  # `connect` sets CLIENT_SECONDS; the upload below takes longer than this in total.
        extension = threading.Thread(target=self.answer_upload, args=(0.08,), daemon=True)
        extension.start()
        started = time.monotonic()
        with unittest.mock.patch.object(server, 'connect', return_value=client_end):
            self.assertEqual(server.call(self.root, request), {'uploaded': 1})
        self.assertGreater(time.monotonic() - started, 0.5)
        extension.join(1)

    def test_an_older_client_gets_only_the_final_frame(self):
        request, client_end = self.chunked_upload()
        extension = threading.Thread(target=self.answer_upload, daemon=True)
        extension.start()
        with client_end.makefile('rwb', buffering=0) as stream:
            server.write_frame(stream, request)
            self.assertEqual(server.read_frame(stream), {'result': {'uploaded': 1}})
        extension.join(1)

    def test_absent_profile_is_refused_at_once_after_the_reconnect_window(self):
        self.disconnect()
        self.coordinator.disconnected_at['profile'] -= server.RECONNECT_SECONDS
        started = time.monotonic()
        with self.assertRaisesRegex(server.Rejected, 'paired_profile_disconnected'):
            self.coordinator.execute(self.request('open'))
        self.assertLess(time.monotonic() - started, 1)

    def events(self, name):
        found = [json.loads(line) for line in self.coordinator.log_stream.getvalue().splitlines()]
        return [event for event in found if event['event'] == name]

    def reconnect(self, **hello):
        client, remote = socket.socketpair()
        thread = threading.Thread(target=self.coordinator.client, args=(client,), daemon=True)
        thread.start()
        stream = remote.makefile('rwb', buffering=0)
        def close():
            try:
                remote.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            stream.close()
            remote.close()
            thread.join(1)
        self.addCleanup(close)
        server.write_frame(stream, {'type': 'native', 'origin': 'chrome-extension://' + 'a' * 32 + '/',
            'hello': {'type': 'hello', 'version': 1, 'profileId': 'profile', 'profileName': 'Fixture', 'pairingCode': '123456',
                      'pairingSecret': 'fixture-secret', **hello}})
        return stream, server.read_frame(stream)

    def test_ping_is_answered_with_pong(self):
        server.write_frame(self.stream, {'type': 'ping'})
        self.assertEqual(server.read_frame(self.stream), {'type': 'pong'})
        self.assertEqual(self.welcome['runtimeRevision'], 9)

    def test_paired_reconnect_replaces_a_stale_link(self):
        _, opened = self.execute_fake(self.request('open', 'first'), {'tabId': 5})
        self.assertIn('result', opened)
        output = {}
        def run():
            try:
                self.coordinator.execute(self.request('list', 'hung'))
            except server.Rejected as error:
                output['error'] = str(error)
        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        server.read_frame(self.stream)
        stream, welcome = self.reconnect(lastDisconnectReason='heartbeat_timeout')
        self.assertEqual(welcome['type'], 'welcome')
        self.assertNotEqual(welcome['sessionId'], self.welcome['sessionId'])
        worker.join(1)
        self.assertEqual(output['error'], 'unknown_outcome_do_not_replay')
        self.thread.join(1)
        self.assertFalse(self.thread.is_alive())
        self.assertIsNone(server.read_frame(self.stream))
        self.assertEqual(self.coordinator.state['leases'], {})
        self.assertEqual(self.coordinator.links['profile']['sessionId'], welcome['sessionId'])
        server.write_frame(stream, {'type': 'ping'})
        self.assertEqual(server.read_frame(stream), {'type': 'pong'})
        lost, = self.events('profile_disconnected')
        self.assertEqual((lost['reason'], lost['droppedLeases']), ('replaced_by_reconnect', 1))
        self.assertEqual(self.events('profile_connected')[-1]['lastDisconnectReason'], 'heartbeat_timeout')

    def test_a_stale_link_is_kept_without_the_pairing_proof(self):
        _, denied = self.reconnect(pairingSecret='wrong')
        self.assertEqual(denied['error']['code'], 'profile_pairing_proof_required')
        self.assertEqual(self.reconnect(profileId='new')[1]['type'], 'welcome')
        _, denied = self.reconnect(profileId='new')
        self.assertEqual(denied['error']['code'], 'profile_already_connected')
        self.assertEqual(self.coordinator.links['profile']['sessionId'], self.welcome['sessionId'])
        self.assertEqual([event['reason'] for event in self.events('profile_connect_rejected')],
                         ['profile_pairing_proof_required', 'profile_already_connected'])

    def test_a_failed_welcome_does_not_leave_a_dead_link(self):
        self.disconnect()
        with unittest.mock.patch.object(self.coordinator, 'welcome', side_effect=BrokenPipeError):
            self.reconnect()
        self.assertNotIn('profile', self.coordinator.links)
        self.assertEqual(self.events('profile_disconnected')[-1]['reason'], 'welcome_failed')
        self.assertEqual(self.reconnect()[1]['type'], 'welcome')

    def test_welcome_reports_installed_extension_version_and_logs_client_version(self):
        ext_dir = self.coordinator.root / 'extension'
        ext_dir.mkdir(parents=True, exist_ok=True)
        (ext_dir / 'manifest.json').write_text(json.dumps({'version': '1.5.12'}), encoding='utf-8')
        stream, welcome = self.reconnect(extensionVersion='1.5.11')
        self.assertEqual(welcome.get('extensionVersion'), '1.5.12')
        self.assertEqual(self.events('profile_connected')[-1].get('extensionVersion'), '1.5.11')
        stream.close()

    def test_resolve_chrome_profile_directory_matches_display_name_and_email_prefix(self):
        chrome_dir = self.coordinator.root / 'fake-chrome'
        chrome_dir.mkdir(parents=True, exist_ok=True)
        (chrome_dir / 'Local State').write_text(json.dumps({
            'profile': {'info_cache': {
                'Default': {'name': 'Personal', 'user_name': 'other@example.com'},
                'Profile 2': {'name': 'Work', 'user_name': 'd.postnik@gmail.com'},
                '--bad-flag': {'name': 'Evil'},
            }}
        }), encoding='utf-8')
        self.assertEqual(server.resolve_chrome_profile_directory('Work', chrome_dir), 'Profile 2')
        self.assertEqual(server.resolve_chrome_profile_directory('d.postnik', chrome_dir), 'Profile 2')
        self.assertEqual(server.resolve_chrome_profile_directory('Default', chrome_dir), 'Default')
        self.assertIsNone(server.resolve_chrome_profile_directory('Evil', chrome_dir))
        self.assertIsNone(server.resolve_chrome_profile_directory('unknown', chrome_dir))

    def test_await_link_wakes_disconnected_profile_respects_cooldown_and_skips_status(self):
        self.disconnect()
        self.coordinator.disconnected_at['profile'] -= server.RECONNECT_SECONDS
        calls = []
        reconnected = []

        def fake_wake(profile_id, profile_name):
            calls.append((profile_id, profile_name))
            def connect_soon():
                time.sleep(0.02)
                stream, _ = self.reconnect()
                reconnected.append(stream)
            threading.Thread(target=connect_soon, daemon=True).start()
            return {'launched': True, 'method': 'chrome_ipc', 'profileDirectory': 'Profile 2'}

        self.coordinator.wake_profile = fake_wake
        with unittest.mock.patch.object(server, 'BRIEF_RECONNECT_SECONDS', 0.01), \
             unittest.mock.patch.object(server, 'WAKE_INITIAL_WAIT_SECONDS', 0.02), \
             unittest.mock.patch.object(server, 'WAKE_WAIT_SECONDS', 1.0):
            # status never wakes Chrome.
            self.coordinator.execute(self.request('status', 'status-1'))
            self.assertEqual(calls, [])
            # list wakes Chrome and succeeds once the profile reconnects.
            worker_out = {}
            def run_list():
                worker_out['res'] = self.coordinator.execute(self.request('list', 'list-1'))
            t = threading.Thread(target=run_list, daemon=True)
            t.start()
            deadline = time.monotonic() + 2
            while not reconnected and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(reconnected)
            wire = server.read_frame(reconnected[0])
            server.write_frame(reconnected[0], {'type': 'response', 'id': wire['id'], 'result': {'tabs': []}})
            t.join(2)
            self.assertEqual(worker_out.get('res'), {'tabs': []})
            self.assertEqual(len(calls), 1)
            self.assertEqual(self.events('profile_wake_attempted')[-1]['profileDirectory'], 'Profile 2')

            # Immediate disconnect + list inside cooldown does not wake a second time.
            reconnected[0].close()
            deadline = time.monotonic() + 1
            while 'profile' in self.coordinator.links and time.monotonic() < deadline:
                time.sleep(0.01)
            self.coordinator.disconnected_at['profile'] -= server.RECONNECT_SECONDS
            with self.assertRaises(server.Rejected):
                self.coordinator.execute(self.request('list', 'list-2'))
            self.assertEqual(len(calls), 1)

    def test_disconnect_reasons_reach_the_log_and_the_error_message(self):
        output = {}
        def run():
            try:
                self.coordinator.execute(self.request('open'))
            except server.Rejected as error:
                output['error'] = str(error)
        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        wire = server.read_frame(self.stream)
        server.write_frame(self.stream, {'type': 'response', 'id': wire['id'], 'error': {'code': server.OPERATION_TIMEOUT}})
        worker.join(1)
        self.assertEqual(output['error'], server.OPERATION_TIMEOUT)
        self.disconnect()
        self.assertEqual(self.events('profile_disconnected')[-1]['reason'], server.OPERATION_TIMEOUT)
        message = self.coordinator.disconnected_message('profile')
        self.assertIn('reconnects by itself', message)

        stream, _ = self.reconnect(lastDisconnectReason='bad reason\n')
        self.assertNotIn('lastDisconnectReason', self.events('profile_connected')[-1])
        server.write_frame(stream, {'type': 'unexpected'})
        server.read_frame(stream)
        deadline = time.monotonic() + 1
        while 'profile' in self.coordinator.links and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(self.events('profile_disconnected')[-1]['reason'], 'read_error:unknown_extension_message')

        self.coordinator.disconnected_at['profile'] -= server.RECONNECT_SECONDS
        with self.assertRaises(server.Rejected) as raised:
            self.coordinator.execute(self.request('list', 'absent'))
        message = str(raised.exception)
        self.assertTrue(message.startswith('paired_profile_disconnected: '))
        for part in ('chrome://extensions', 'Reconnect', 'Settings > Browser', 'read_error:unknown_extension_message'):
            self.assertIn(part, message)
        wait, = self.events('reconnect_wait')
        self.assertFalse(wait['connected'])
        self.assertGreaterEqual(wait['waitedMs'], 300)
        log = self.coordinator.log_stream.getvalue()
        for secret in ('fixture-secret', self.token, self.grant['capability'], self.welcome['capability'], '123456'):
            self.assertNotIn(secret, log)

    def test_a_handshake_in_flight_succeeds_after_the_reconnect_window(self):
        self.disconnect()
        self.coordinator.disconnected_at['profile'] -= server.RECONNECT_SECONDS
        self.execute_while_disconnected('status')
        self.assertEqual(self.reconnect()[1]['type'], 'welcome')
        deadline = time.monotonic() + 1
        while not self.events('reconnect_wait') and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(self.events('reconnect_wait')[0]['connected'])

    def test_a_closed_log_reader_does_not_break_the_coordinator(self):
        read_end, write_end = os.pipe()
        os.close(read_end)
        stream = os.fdopen(write_end, 'wb', buffering=0)
        self.addCleanup(stream.close)
        self.coordinator.log_stream = unittest.mock.Mock(write=lambda line: stream.write(line.encode()))
        self.coordinator.log_event('fixture')
        self.assertIsNone(self.coordinator.log_stream)
        self.coordinator.log_event('fixture')

    def test_detached_event_preserves_connection_grant_and_other_tabs(self):
        _, first = self.execute_fake(self.request('open', 'open-first'), {'tabId': 5})
        _, second = self.execute_fake(self.request('open', 'open-second'), {'tabId': 6})
        self.coordinator.state['leases']['other-profile'] = {'profileId': 'other', 'chatId': 'chat', 'tabId': 5}
        server.write_frame(self.stream, {'type': 'event', 'event': 'detached', 'profileId': 'profile', 'tabId': 5})
        # A framed request/response after the event proves the native connection stayed usable.
        _, result = self.execute_fake(self.request('list', 'after-detach'), {'tabs': []})
        self.assertNotIn('error', result)
        self.assertNotIn(first['result']['leaseId'], self.coordinator.state['leases'])
        self.assertIn(second['result']['leaseId'], self.coordinator.state['leases'])
        self.assertIn('other-profile', self.coordinator.state['leases'])
        self.assertIn('chat', self.coordinator.state['grants'])
        persisted = json.loads((self.root / 'state.json').read_text())
        self.assertNotIn(first['result']['leaseId'], persisted['leases'])
        request = self.request('read', 'remaining-tab')
        request['leaseId'] = second['result']['leaseId']
        _, result = self.execute_fake(request, {'text': 'still usable'})
        self.assertEqual(result['result']['text'], 'still usable')

    def test_detach_during_release_and_repeated_late_event_are_idempotent(self):
        _, opened = self.execute_fake(self.request('open', 'release-open'), {'tabId': 5})
        request = self.request('release', 'release')
        request['leaseId'] = opened['result']['leaseId']
        result = {}
        def release():
            try:
                result['value'] = self.coordinator.execute(request)
            except Exception as error:
                result['error'] = str(error)
        worker = threading.Thread(target=release)
        worker.start()
        wire = server.read_frame(self.stream)
        event = {'type': 'event', 'event': 'detached', 'profileId': 'profile', 'tabId': 5}
        server.write_frame(self.stream, event)
        server.write_frame(self.stream, {'type': 'response', 'id': wire['id'], 'result': {'released': True}})
        worker.join(2)
        self.assertFalse(worker.is_alive())
        self.assertEqual(result, {'value': {'released': True}})
        server.write_frame(self.stream, event)
        _, result = self.execute_fake(self.request('list', 'after-release'), {'tabs': []})
        self.assertNotIn('error', result)
        self.assertEqual(self.coordinator.state['leases'], {})
        self.assertIn('chat', self.coordinator.state['grants'])

    def test_unknown_extension_event_fails_closed(self):
        server.write_frame(self.stream, {'type': 'event', 'event': 'unknown', 'profileId': 'profile', 'tabId': 5})
        reply = server.read_frame(self.stream)
        self.assertEqual(reply['error']['code'], 'unknown_extension_message')
        self.thread.join(1)
        self.assertNotIn('profile', self.coordinator.links)

    def test_detached_event_rejects_wrong_profile(self):
        server.write_frame(self.stream, {'type': 'event', 'event': 'detached', 'profileId': 'other', 'tabId': 5})
        reply = server.read_frame(self.stream)
        self.assertEqual(reply['error']['code'], 'detached_profile_mismatch')
        self.thread.join(1)
        self.assertNotIn('profile', self.coordinator.links)

    def test_detached_event_rejects_boolean_tab(self):
        server.write_frame(self.stream, {'type': 'event', 'event': 'detached', 'profileId': 'profile', 'tabId': True})
        reply = server.read_frame(self.stream)
        self.assertEqual(reply['error']['code'], 'detached_tab_required')
        self.thread.join(1)
        self.assertNotIn('profile', self.coordinator.links)

    def test_stop_revokes_grant_and_detaches(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        self.control('revoke', chatId='chat')
        wire = server.read_frame(self.stream)
        self.assertEqual(wire['type'], 'revoke')
        self.assertEqual(wire['profileId'], 'profile')
        with self.assertRaisesRegex(server.Rejected, 'revoked'):
            self.coordinator.execute(self.request('list', 'after-revoke'))
        restarted = server.Coordinator(self.root, 'a' * 32)
        self.assertNotIn('chat', restarted.state['grants'])
        restarted.database.close()

    def test_per_chat_action_id_isolation_and_idempotence(self):
        # scoped_action_id is idempotent and isolates identical raw IDs across chats.
        first = server.scoped_action_id('chat-1', 'list-1')
        self.assertRegex(first, r'^act_[0-9a-f]{32}$')
        self.assertEqual(server.scoped_action_id('chat-1', first), first)
        self.assertNotEqual(first, server.scoped_action_id('chat-2', 'list-1'))

        grant2 = self.control('grant', chatId='chat-2', projectRoot=str(self.root))
        req1 = self.request('list', 'list-1')
        req2 = {'type': 'execute', 'id': 'list-1', 'operation': 'list', 'params': {},
                'chatId': 'chat-2', 'profileId': 'profile', 'capability': grant2['capability']}
        _, out1 = self.execute_fake(req1, {'tabs': []})
        _, out2 = self.execute_fake(req2, {'tabs': []})
        self.assertNotIn('error', out1)
        self.assertNotIn('error', out2)
        with self.assertRaisesRegex(server.Rejected, 'action_already_dispatched_observe_before_next_action'):
            self.coordinator.execute(req1)

    def test_chunked_upload_same_action_id_across_two_chats(self):
        self.coordinator.links['profile']['revision'] = 4
        grant2 = self.control('grant', chatId='chat-2', projectRoot=str(self.root))
        payload = b'z' * (server.INLINE_UPLOAD_BYTES + 1024)
        big = self.root / 'big.bin'
        big.write_bytes(payload)

        _, open1 = self.execute_fake(self.request('open', 'open-c1'), {'tabId': 11})
        lease1 = open1['result']['leaseId']
        open2_req = {'type': 'execute', 'id': 'open-c2', 'operation': 'open', 'params': {},
                     'chatId': 'chat-2', 'profileId': 'profile', 'capability': grant2['capability']}
        _, open2 = self.execute_fake(open2_req, {'tabId': 12})
        lease2 = open2['result']['leaseId']

        for chat_id, cap, lease_id in (('chat', self.grant['capability'], lease1), ('chat-2', grant2['capability'], lease2)):
            req = {'type': 'execute', 'id': 'upload-1', 'operation': 'upload', 'leaseId': lease_id,
                   'params': {'ref': 'ref_1', 'expectedURL': 'https://example.test/', 'documentToken': 'doc1', 'paths': [str(big)]},
                   'chatId': chat_id, 'profileId': 'profile', 'capability': cap}
            result = {}
            def run(r=req, res=result):
                try:
                    res['value'] = self.coordinator.execute(r)
                except Exception as err:
                    res['error'] = str(err)
            worker = threading.Thread(target=run)
            worker.start()
            for _ in range(2):
                chunk = server.read_frame(self.stream)
                self.assertEqual(chunk['type'], 'upload-chunk')
                server.write_frame(self.stream, {'type': 'response', 'id': chunk['id'], 'result': {'staged': True}})
            final = server.read_frame(self.stream)
            self.assertEqual(final['operation'], 'upload')
            server.write_frame(self.stream, {'type': 'response', 'id': final['id'], 'result': {'uploaded': 1}})
            worker.join(2)
            self.assertEqual(result, {'value': {'uploaded': 1}})

        # Repeat upload-1 in chat-1 is rejected before staging.
        dup = {'type': 'execute', 'id': 'upload-1', 'operation': 'upload', 'leaseId': lease1,
               'params': {'ref': 'ref_1', 'expectedURL': 'https://example.test/', 'documentToken': 'doc1', 'paths': [str(big)]},
               'chatId': 'chat', 'profileId': 'profile', 'capability': self.grant['capability']}
        with self.assertRaisesRegex(server.Rejected, 'action_already_dispatched_observe_before_next_action'):
            self.coordinator.execute(dup)

    def test_lease_fence_blocks_mutations_after_unknown_until_observation_and_allows_release(self):
        _, opened = self.execute_fake(self.request('open', 'open-fence'), {'tabId': 21})
        lease = opened['result']['leaseId']
        # Simulate send failure on input -> unknown outcome sets observationRequired on lease.
        orig_send = self.coordinator.links['profile']['link'].send
        def fail_once(wire):
            raise OSError('broken pipe')
        self.coordinator.links['profile']['link'].send = fail_once
        inp1 = self.request('input', 'inp-unknown', action='click', ref='ref_1', expectedURL='https://e.test/', documentToken='d1')
        inp1['leaseId'] = lease
        with self.assertRaisesRegex(server.Rejected, 'unknown_outcome_do_not_replay'):
            self.coordinator.execute(inp1)
        self.coordinator.links['profile']['link'].send = orig_send
        self.assertTrue(self.coordinator.state['leases'][lease].get('observationRequired'))

        # Next input with brand-new actionId is blocked BEFORE writing to actions.
        inp2 = self.request('input', 'inp-after-unknown', action='click', ref='ref_2', expectedURL='https://e.test/', documentToken='d1')
        inp2['leaseId'] = lease
        with self.assertRaisesRegex(server.Rejected, 'unknown_outcome_observe_required'):
            self.coordinator.execute(inp2)
        self.assertIsNone(self.coordinator.database.execute('SELECT 1 FROM actions WHERE id=?',
                          (server.scoped_action_id('chat', 'inp-after-unknown'),)).fetchone())

        # Upload is also blocked before writing to actions.
        up_file = self.root / 'doc.txt'
        up_file.write_text('hello')
        up1 = self.request('upload', 'up-after-unknown', ref='ref_3', expectedURL='https://e.test/', documentToken='d1', paths=[str(up_file)])
        up1['leaseId'] = lease
        with self.assertRaisesRegex(server.Rejected, 'unknown_outcome_observe_required'):
            self.coordinator.execute(up1)
        self.assertIsNone(self.coordinator.database.execute('SELECT 1 FROM actions WHERE id=?',
                          (server.scoped_action_id('chat', 'up-after-unknown'),)).fetchone())

        # Failed read does NOT clear the fence.
        read_fail = self.request('read', 'read-fail')
        read_fail['leaseId'] = lease
        result = {}
        def run_fail():
            try:
                self.coordinator.execute(read_fail)
            except server.Rejected as err:
                result['error'] = str(err)
        t = threading.Thread(target=run_fail)
        t.start()
        wire = server.read_frame(self.stream)
        server.write_frame(self.stream, {'type': 'response', 'id': wire['id'], 'error': {'code': 'tab_unreachable'}})
        t.join(2)
        self.assertEqual(result['error'], 'tab_unreachable')
        self.assertTrue(self.coordinator.state['leases'][lease].get('observationRequired'))

        # Successful read clears the fence, and subsequent input succeeds.
        read_ok = self.request('read', 'read-ok')
        read_ok['leaseId'] = lease
        _, read_res = self.execute_fake(read_ok, {'url': 'https://e.test/', 'documentToken': 'd2', 'text': 'ok', 'controls': []})
        self.assertNotIn('error', read_res)
        self.assertFalse(self.coordinator.state['leases'][lease].get('observationRequired'))

        _, inp_res = self.execute_fake(inp2, {'ok': True})
        self.assertEqual(inp_res, {'result': {'ok': True}})

        # Fence again, and verify release is still allowed under fence.
        self.coordinator.state['leases'][lease]['observationRequired'] = True
        rel = self.request('release', 'rel-under-fence', close=True)
        rel['leaseId'] = lease
        _, rel_res = self.execute_fake(rel, {'released': True})
        self.assertEqual(rel_res, {'result': {'released': True}})

    def test_batch_input_requires_extension_revision_5_before_journaling(self):
        _, opened = self.execute_fake(self.request('open', 'open-batch'), {'tabId': 25})
        lease = opened['result']['leaseId']
        self.coordinator.links['profile']['revision'] = 4
        batch_req = self.request('input', 'batch-1', action='batch', expectedURL='https://e.test/', documentToken='d1',
                                 steps=[{'action': 'type', 'ref': 'ref_1', 'text': 'hello'}])
        batch_req['leaseId'] = lease
        with self.assertRaisesRegex(server.Rejected, 'extension_update_required'):
            self.coordinator.execute(batch_req)
        # Rejected before journaling so the same actionId works after extension reload to rev 5.
        self.assertIsNone(self.coordinator.database.execute('SELECT 1 FROM actions WHERE id=?',
                          (server.scoped_action_id('chat', 'batch-1'),)).fetchone())
        self.coordinator.links['profile']['revision'] = 5
        _, res = self.execute_fake(batch_req, {'performed': 'batch', 'completed': 1, 'total': 1})
        self.assertEqual(res['result']['completed'], 1)

    def test_adapter_refuses_arguments_an_older_coordinator_does_not_check(self):
        active = {'url': 'https://example.test', 'active': True}
        current = self.coordinator.status()
        self.assertEqual(current['extensionRevision'], server.EXTENSION_REVISION)
        older = {key: value for key, value in current.items() if key != 'extensionRevision'}
        with unittest.mock.patch.object(server, 'call', return_value=older) as call:
            with self.assertRaisesRegex(server.Rejected, 'extension_update_required'):
                server.require_current_coordinator('/unused', 'open', active)
            call.assert_called_once_with('/unused', {'type': 'status'})
            call.reset_mock()
            server.require_current_coordinator('/unused', 'open', {'url': 'https://example.test'})
            call.assert_not_called()
        with unittest.mock.patch.object(server, 'call', return_value=current):
            server.require_current_coordinator('/unused', 'open', active)

    def test_background_tab_activation_schema_and_revision_6_gate(self):
        self.assertEqual(server.EXTENSION_REVISION, 6)
        open_schema = server.tool_schema('open')['inputSchema']['properties']['params']['properties']
        read_schema = server.tool_schema('read')['inputSchema']['properties']['params']['properties']
        shot_schema = server.tool_schema('screenshot')['inputSchema']['properties']['params']['properties']
        self.assertEqual(open_schema['active']['type'], 'boolean')
        self.assertEqual(read_schema['activate']['type'], 'boolean')
        self.assertEqual(shot_schema['activate']['type'], 'boolean')

        self.assertEqual(server.required_revision('open', {'url': 'https://example.test'}), 1)
        self.assertEqual(server.required_revision('open', {'url': 'https://example.test', 'active': True}), 6)
        self.assertEqual(server.required_revision('read', {}), 1)
        self.assertEqual(server.required_revision('read', {'activate': True}), 6)
        self.assertEqual(server.required_revision('screenshot', {}), 1)
        self.assertEqual(server.required_revision('screenshot', {'activate': True}), 6)

        _, opened = self.execute_fake(self.request('open', 'open-bg', url='https://example.test'), {'tabId': 26})
        lease = opened['result']['leaseId']
        self.coordinator.links['profile']['revision'] = 5

        open_active = self.request('open', 'open-act-1', url='https://example.test', active=True)
        read_active = self.request('read', 'read-act-1', activate=True)
        read_active['leaseId'] = lease
        shot_active = self.request('screenshot', 'shot-act-1', activate=True)
        shot_active['leaseId'] = lease

        for req, raw_id in ((open_active, 'open-act-1'), (read_active, 'read-act-1'), (shot_active, 'shot-act-1')):
            with self.assertRaisesRegex(server.Rejected, 'extension_update_required'):
                self.coordinator.execute(req)
            self.assertIsNone(self.coordinator.database.execute('SELECT 1 FROM actions WHERE id=?',
                              (server.scoped_action_id('chat', raw_id),)).fetchone())

        self.coordinator.links['profile']['revision'] = 6
        wire_open, out_open = self.execute_fake(open_active, {'tabId': 27})
        self.assertTrue(wire_open['params']['active'])
        self.assertEqual(out_open['result']['tabId'], 27)

        wire_read, out_read = self.execute_fake(read_active, {'text': 'ok', 'visibilityState': 'visible'})
        self.assertTrue(wire_read['params']['activate'])
        self.assertEqual(out_read['result']['visibilityState'], 'visible')

        wire_shot, out_shot = self.execute_fake(shot_active, {'base64': 'abc', 'width': 10, 'height': 10})
        self.assertTrue(wire_shot['params']['activate'])
        self.assertEqual(out_shot['result']['width'], 10)


class MigrationAndShaping(unittest.TestCase):
    def test_actions_migration_creates_backup_duplicates_legacy_and_is_rollback_safe(self):
        import sqlite3
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            root.chmod(0o700)
            db_path = root / 'actions.sqlite'
            conn = sqlite3.connect(db_path)
            conn.execute('CREATE TABLE actions (id TEXT PRIMARY KEY, chat TEXT, operation TEXT, state TEXT)')
            conn.execute("INSERT INTO actions VALUES ('list-1', 'chat-a', 'list', 'completed')")
            conn.execute("INSERT INTO actions VALUES ('inp-1', 'chat-a', 'input', 'dispatched')")
            conn.execute("INSERT INTO actions VALUES ('up-1', 'chat-a', 'upload', 'unknown')")
            conn.commit()
            conn.close()

            coord = server.Coordinator(root, 'a' * 32)
            try:
                backup = root / 'actions.sqlite.pre-v1.bak'
                self.assertTrue(backup.exists())
                self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
                self.assertEqual(coord.database.execute('PRAGMA user_version').fetchone()[0], 1)
                # Pre-upgrade rows have act_... counterparts; dispatched became unknown.
                self.assertEqual(coord.database.execute('SELECT state FROM actions WHERE id=?',
                                 (server.scoped_action_id('chat-a', 'list-1'),)).fetchone(), ('completed',))
                self.assertEqual(coord.database.execute('SELECT state FROM actions WHERE id=?',
                                 (server.scoped_action_id('chat-a', 'inp-1'),)).fetchone(), ('unknown',))
                self.assertEqual(coord.database.execute('SELECT state FROM actions WHERE id=?',
                                 (server.scoped_action_id('chat-a', 'up-1'),)).fetchone(), ('unknown',))
                # Rollback safety: schema is unchanged (id TEXT PRIMARY KEY) and two chats' act_... rows coexist.
                cols = [row[1] for row in coord.database.execute('PRAGMA table_info(actions)').fetchall()]
                self.assertEqual(cols, ['id', 'chat', 'operation', 'state'])
                coord.database.execute('INSERT INTO actions VALUES (?,?,?,?)',
                                       (server.scoped_action_id('chat-b', 'list-1'), 'chat-b', 'list', 'completed'))
                coord.database.commit()
            finally:
                coord.database.close()

            # Second startup is idempotent and keeps user_version=1.
            coord2 = server.Coordinator(root, 'a' * 32)
            try:
                self.assertEqual(coord2.database.execute('PRAGMA user_version').fetchone()[0], 1)
            finally:
                coord2.database.close()

    def test_actions_migration_failure_rolls_back_and_fails_closed(self):
        import sqlite3
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            root.chmod(0o700)
            db_path = root / 'actions.sqlite'
            conn = sqlite3.connect(db_path)
            conn.execute('CREATE TABLE actions (id TEXT PRIMARY KEY, chat TEXT, operation TEXT, state TEXT)')
            conn.execute("INSERT INTO actions VALUES ('legacy-1', 'chat-a', 'list', 'completed')")
            conn.execute("CREATE TRIGGER fail_insert BEFORE INSERT ON actions BEGIN SELECT RAISE(ABORT, 'boom'); END")
            conn.commit()
            conn.close()

            with self.assertRaisesRegex(server.Rejected, 'actions_migration_failed'):
                server.migrate_actions_db(db_path)

            verify = sqlite3.connect(db_path)
            try:
                self.assertEqual(verify.execute('PRAGMA user_version').fetchone()[0], 0)
                self.assertIsNone(verify.execute('SELECT 1 FROM actions WHERE id=?',
                                  (server.scoped_action_id('chat-a', 'legacy-1'),)).fetchone())
            finally:
                verify.close()

    def test_mixed_version_mcp_against_legacy_coordinator_avoids_cross_chat_collision(self):
        with tempfile.TemporaryDirectory(prefix='uc-mix-', dir='/tmp') as directory:
            root = Path(directory)
            root.chmod(0o700)
            seen_ids = {}
            listener = socket.socket(socket.AF_UNIX)
            listener.bind(str(root / 'coordinator.sock'))
            listener.listen(8)
            stop = threading.Event()

            def legacy_coordinator():
                # Simulates pre-v7 Coordinator: raw PRIMARY KEY on request['id'] without chat scoping.
                listener.settimeout(0.1)
                while not stop.is_set():
                    try:
                        conn, _ = listener.accept()
                    except socket.timeout:
                        continue
                    except OSError:
                        break
                    with conn, conn.makefile('rwb', buffering=0) as stream:
                        req = server.read_frame(stream)
                        rid = req['id']
                        if rid in seen_ids:
                            server.write_frame(stream, {'error': {'code': 'action_already_dispatched_observe_before_next_action'}})
                        else:
                            seen_ids[rid] = req['chatId']
                            server.write_frame(stream, {'result': {'tabs': [], 'receivedId': rid, 'params': req.get('params', {})}})

            host = threading.Thread(target=legacy_coordinator, daemon=True)
            host.start()
            try:
                cap1 = root / 'cap1'
                cap1.write_text('a' * 32)
                cap1.chmod(0o600)
                cap2 = root / 'cap2'
                cap2.write_text('b' * 32)
                cap2.chmod(0o600)

                def call_mcp(chat_id, cap_path, tool_calls, extra_args=()):
                    msgs = [{'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {}}]
                    for idx, tc in enumerate(tool_calls, start=2):
                        msgs.append({'jsonrpc': '2.0', 'id': idx, 'method': 'tools/call', 'params': tc})
                    proc = subprocess.run([sys.executable, '-I', str(Path(server.__file__).resolve()), 'mcp',
                        '--state-dir', str(root), '--chat-id', chat_id, '--profile-id', 'profile',
                        '--capability-file', str(cap_path), *extra_args],
                        input=''.join(json.dumps(m) + '\n' for m in msgs), text=True, capture_output=True, timeout=5)
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    return [json.loads(line) for line in proc.stdout.splitlines()][1:]

                r1 = call_mcp('chat-1', cap1, [
                    {'name': 'switchboard_user_chrome_list', 'arguments': {'actionId': 'list-1'}},
                    {'name': 'switchboard_user_chrome_list', 'arguments': {'actionId': 'list-1'}},
                    {'name': 'switchboard_user_chrome_list', 'arguments': {'actionId': 123}},
                    {'name': 'switchboard_user_chrome_list', 'arguments': {'actionId': True}},
                    {'name': 'switchboard_user_chrome_read', 'arguments': {'leaseId': 'l1', 'params': {'mode': 'controls', 'maxTextChars': 999, 'maxControls': 50.0, 'waitSeconds': 1}}},
                    {'name': 'switchboard_user_chrome_read', 'arguments': {'leaseId': 'l1', 'params': {'mode': 'controls', 'maxControls': True}}},
                    {'name': 'switchboard_user_chrome_read', 'arguments': {'leaseId': 'l1', 'params': {'mode': 'controls', 'maxControls': 50.5}}},
                    {'name': 'switchboard_user_chrome_read', 'arguments': {'leaseId': 'l1', 'params': {'mode': 'bogus'}}},
                ])
                r2 = call_mcp('chat-2', cap2, [
                    {'name': 'switchboard_user_chrome_list', 'arguments': {'actionId': 'list-1'}},
                ])
                # Chat 1 first list-1 succeeds; second list-1 rejected; Chat 2 list-1 succeeds!
                self.assertFalse(r1[0]['result'].get('isError', False))
                self.assertTrue(r1[1]['result'].get('isError'))
                self.assertIn('action_already_dispatched', r1[1]['result']['content'][0]['text'])
                self.assertFalse(r2[0]['result'].get('isError', False))
                # Non-string actionIds rejected with invalid_params.
                self.assertEqual(r1[2]['result']['content'][0]['text'], 'invalid_params')
                self.assertEqual(r1[3]['result']['content'][0]['text'], 'invalid_params')
                # mode=controls ignores maxTextChars, accepts 50.0, strips shaping keys, and sets controlsOnly.
                self.assertFalse(r1[4]['result'].get('isError', False))
                forwarded = json.loads(r1[4]['result']['content'][0]['text'])
                self.assertEqual(forwarded['params'], {'waitSeconds': 1, 'controlsOnly': True})
                # bool, non-integer float, invalid mode rejected with invalid_params.
                self.assertEqual(r1[5]['result']['content'][0]['text'], 'invalid_params')
                self.assertEqual(r1[6]['result']['content'][0]['text'], 'invalid_params')
                self.assertEqual(r1[7]['result']['content'][0]['text'], 'invalid_params')
            finally:
                stop.set()
                listener.close()
                host.join(2)

    def test_format_observation_controls_pagination_text_data_url_and_find_emoji(self):
        cyrillic_controls = [
            {'ref': f'ref_{i}', 'role': 'textbox', 'type': 'text', 'name': f'Поле формы номер {i} с длинной подписью',
             'value': f'Значение {i}', 'disabled': False, 'sensitive': False, 'placeholder': ''}
            for i in range(200)
        ]
        big_text = ('Привет мир! ' * 2000)[:24000]
        raw = {'url': 'https://invoice.example.test/form', 'title': 'Счёт-фактура', 'documentToken': 'tok-123',
               'text': big_text, 'controls': cyrillic_controls, 'truncated': False}

        # read(mode='full') without shaping returns exact same object.
        self.assertIs(server.format_observation('read', raw), raw)

        # Controls mode under 5500B budget paginates all the way to control #199 in bounded calls.
        seen_refs = []
        offset = 0
        pages = 0
        while True:
            page = server.format_observation('read', raw, mode='controls', controls_offset=offset, max_bytes=5500)
            encoded = server.encode_compact(page).encode('utf-8')
            self.assertLessEqual(len(encoded), 5500)
            self.assertNotIn('text', page)
            self.assertEqual(page['textChars'], len(big_text))
            self.assertEqual(page['controlCount'], 200)
            seen_refs.extend(c['ref'] for c in page['controls'])
            pages += 1
            if not page['controlsTruncated']:
                break
            offset = page['nextControlsOffset']
            self.assertLess(pages, 10)
        self.assertEqual(seen_refs[-1], 'ref_199')
        self.assertEqual(len(seen_refs), 200)

        # Under 9000B Antigravity budget, 200 controls fit in <= 4 pages.
        offset = 0
        pages_9k = 0
        while True:
            page = server.format_observation('read', raw, mode='controls', controls_offset=offset, max_bytes=9000)
            self.assertLessEqual(len(server.encode_compact(page).encode('utf-8')), 9000)
            pages_9k += 1
            if not page['controlsTruncated']:
                break
            offset = page['nextControlsOffset']
        self.assertLessEqual(pages_9k, 4)

        # Text mode respects max_bytes and maxTextChars=0.
        txt_page = server.format_observation('read', raw, mode='text', max_bytes=5500)
        self.assertLessEqual(len(server.encode_compact(txt_page).encode('utf-8')), 5500)
        self.assertNotIn('controls', txt_page)
        self.assertTrue(txt_page['textTruncated'])
        self.assertGreater(txt_page['nextTextOffset'], 0)

        txt_zero = server.format_observation('read', raw, mode='text', max_text_chars=0, max_bytes=5500)
        self.assertEqual(txt_zero['text'], '')
        self.assertTrue(txt_zero['textTruncated'])
        self.assertEqual(txt_zero['nextTextOffset'], 0)

        # Giant 10 KiB data: URL in a single control is compacted and stays within budget.
        giant_raw = dict(raw, controls=[{'ref': 'ref_0', 'role': 'link', 'name': 'Download', 'href': 'data:image/png;base64,' + 'A' * 10240}])
        giant_page = server.format_observation('read', giant_raw, mode='controls', max_bytes=5500)
        self.assertLessEqual(len(server.encode_compact(giant_page).encode('utf-8')), 5500)
        self.assertTrue(giant_page['controls'][0]['href'].startswith('data:...('))

        # find with emoji (astral Unicode) before match computes accurate textExcerpt in Python.
        emoji_text = '🚀🔥🎉 ' * 40 + 'Итого к оплате: 1 250 USD по счёту #42 ' + 'дополнительный текст ' * 30
        find_raw = {'url': 'https://invoice.example.test/form', 'documentToken': 'tok-123',
                    'text': emoji_text, 'matches': 999, 'controls': []}
        found = server.format_observation('find', find_raw, query='к оплате', max_bytes=5500)
        self.assertLessEqual(len(server.encode_compact(found).encode('utf-8')), 5500)
        self.assertNotIn('text', found)
        self.assertIn('Итого к оплате: 1 250 USD', found['textExcerpt'])
        self.assertEqual(found['controls'], [])

        # find with no match omits textExcerpt cleanly.
        not_found = server.format_observation('find', dict(find_raw, matches=-1), query='несуществующее_слово', max_bytes=5500)
        self.assertNotIn('textExcerpt', not_found)


if __name__ == '__main__':
    unittest.main()
