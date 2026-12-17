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
                self.assertEqual(process.returncode, 0, process.stderr.read())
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
        self.assertEqual(rows, [('chunk-up-1', 'upload', 'completed')])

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
        row = self.coordinator.database.execute('SELECT state FROM actions WHERE id=?', ('action',)).fetchone()
        self.assertEqual(row[0], 'unknown')

    def test_disconnect_clears_unusable_session_leases(self):
        _, output = self.execute_fake(self.request('open'), {'tabId': 5})
        self.assertIn(output['result']['leaseId'], self.coordinator.state['leases'])
        self.remote.shutdown(socket.SHUT_RDWR)
        self.thread.join(1)
        self.assertEqual(self.coordinator.state['leases'], {})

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


if __name__ == '__main__':
    unittest.main()
