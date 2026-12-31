#!/usr/bin/env python3
"""Cheap CLI command policy checks; never launches a build."""
import contextlib
import importlib.util
import io
import fcntl
import json
import os
import re
import runpy
import sys
import time
from pathlib import Path
import unittest
import tempfile
import subprocess
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('verify_project', Path(__file__).with_name('verify-project.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class FingerprintTests(unittest.TestCase):
    def test_the_shims_of_one_nono_process_do_not_change_the_toolchain(self):
        def identity(path):
            done = subprocess.CompletedProcess([], 0, stdout='1', stderr='')
            with tempfile.TemporaryDirectory() as checkout, patch.dict(os.environ, {'PATH': path}), \
                    patch.object(module.subprocess, 'run', return_value=done), patch.object(module.platform, 'platform', return_value='test'):
                return module.fingerprint(Path(checkout))
        plain = identity('/usr/bin:/bin')
        self.assertEqual(plain['environment']['PATH'], '/usr/bin:/bin')
        for root in ('/private/tmp', '/tmp'):
            for name in ('11-22-ab', '33-44-cd'):
                self.assertEqual(identity(f'{root}/nono-tool-sandbox-{name}/shims:/usr/bin:/bin'), plain)
        for other in ('/opt/tools:/usr/bin:/bin', '/tmp/nono-tool-sandbox-1/other:/usr/bin:/bin', '/tmp/x/nono-tool-sandbox-1/shims:/usr/bin:/bin'):
            self.assertNotEqual(identity(other)['environment'], plain['environment'])


class CommandPolicyTests(unittest.TestCase):
    def test_clone_fallback_removes_only_its_partial_copy(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'source'
            source.mkdir()
            (source / 'asset').write_text('verified')
            destination = root / 'target'
            unrelated = root / 'unrelated'
            unrelated.write_text('preserve')
            def failed_copy(argv, **kwargs):
                partial = Path(argv[-1])
                partial.mkdir()
                (partial / 'partial').write_text('failed copy')
                return subprocess.CompletedProcess(argv, 1)
            with patch.object(module.subprocess, 'run', side_effect=failed_copy):
                module.clone_bundle(source, destination)
            self.assertEqual((destination / 'asset').read_text(), 'verified')
            self.assertFalse((destination / 'partial').exists())
            self.assertEqual(unrelated.read_text(), 'preserve')
            with self.assertRaises(ValueError):
                module.clone_bundle(source, destination)

    def test_verification_suite_is_fixed_command(self):
        self.assertEqual(module.command_for({'kind': 'verification-tests'}),
                         (['python3', '-B', 'scripts/test-verification.py'], '.'))
        with self.assertRaises(ValueError):
            module.command_for({'kind': 'verification-tests', 'filters': ['anything']})

    def test_native_build(self):
        self.assertEqual(module.command_for({'kind': 'build'}), (['zsh', 'scripts/build-app.sh'], '.'))

    def test_native_filter_is_literal_argument(self):
        command, cwd = module.command_for({'kind': 'native-tests', 'filters': ['QueueTests; touch /tmp/no']})
        self.assertEqual(command[-1], 'QueueTests; touch /tmp/no')
        self.assertEqual(cwd, '.')

    def test_reject_unscoped_or_injected_checks(self):
        for check in [{'kind': 'shell'}, {'kind': 'native-tests'}, {'kind': 'web-tests'},
                      {'kind': 'web-tests', 'filters': ['--help']},
                      {'kind': 'web-tests', 'filters': ['src/../other.test.ts']},
                      {'kind': 'build', 'filters': ['x']}]:
            with self.subTest(check=check), self.assertRaises(ValueError):
                module.command_for(check)

    def test_full_native_requires_scope_reason(self):
        self.assertEqual(module.command_for({'kind': 'native-tests'}, 'toolchain change'), (['zsh', 'scripts/test.sh'], '.'))

    def test_full_native_rejects_blank_or_nontext_reason(self):
        for reason in ['  ', 1, True, ['toolchain']]:
            with self.subTest(reason=reason), self.assertRaises(ValueError):
                module.command_for({'kind': 'native-tests'}, reason)

    def test_scoped_web_tests(self):
        self.assertEqual(module.command_for({'kind': 'web-tests', 'filters': ['src/protocol/snapshot.test.ts']})[0],
                         ['npm', 'test', '--', 'src/protocol/snapshot.test.ts'])

    def test_cli_ergonomics_multi_filters_cancel_reason_and_run_hint(self):
        script = str(Path(module.__file__).resolve())
        with tempfile.TemporaryDirectory() as directory:
            state_dir = Path(directory) / 'state'
            res_run = subprocess.run(
                [sys.executable, '-B', script, '--state-dir', str(state_dir), 'run', '--batch', 'abc123'],
                capture_output=True, text=True,
            )
            self.assertNotEqual(res_run.returncode, 0)
            self.assertIn('takes no batch ID', res_run.stderr)

            res_cancel = subprocess.run(
                [sys.executable, '-B', script, '--state-dir', str(state_dir), 'cancel', 'missing-task', '--reason', 'user override'],
                capture_output=True, text=True,
            )
            self.assertNotIn('unrecognized arguments', res_cancel.stderr)



class AppCodeTests(unittest.TestCase):
    def test_app_code_covers_every_bundle_input_of_the_build_script(self):
        script = Path(module.__file__).with_name('build-app.sh').read_text()
        sources = set(module.re.findall(r'^\s*cp (?:-R )?((?!-c)[^\s{*"]+)', script, module.re.M))
        self.assertIn('MailRuntime/server.py', sources)
        for source in sources:
            if source.startswith('.build/'):
                continue
            path = source if Path(source).suffix else source.rstrip('/') + '/file'
            with self.subTest(source=source):
                self.assertTrue(module.is_app_code(path))

    def test_app_code_classification(self):
        for path in ('Sources/AppUI/ChatView.swift', 'Package.swift', 'VERSION', 'ChatDirectoryRuntime/server.py',
                     'Skills/verify-app/SKILL.md', '.agents/skills/cross-review/SKILL.md', 'scripts/build-app.sh',
                     'scripts/app-version.py'):
            self.assertTrue(module.is_app_code(path), path)
        for path in ('ChatDirectoryRuntime/host_resources.py', 'ChatDirectoryRuntime/host_locks.py'):
            self.assertIn(path, module.APP_CODE_FILES)
            self.assertIn(path, module.BUILD_TOOLCHAIN_PATHS)
        for path in ('Tests/AppCoreTests/CoreTests.swift', 'scripts/verify-project.py', 'scripts/test.sh', 'AGENTS.md', 'CHANGELOG.md', 'changelog.d/e4-abc.md',
                     'scripts/test-app-version.py', 'Web/src/App.tsx', '.github/workflows/ci.yml', 'SandboxRuntime/test_mcp_host.py', 'SandboxRuntime/README.md',
                     'UserChromeExtension/controller.test.js', '.agents/skills/access-review/SKILL.md', 'SourcesOld/x.swift'):
            self.assertFalse(module.is_app_code(path), path)

    def test_live_flags_are_mutually_exclusive(self):
        result = subprocess.run([sys.executable, '-B', str(Path(module.__file__)), 'submit-files', '--title', 't', '--files', 'a',
                                 '--needs-live', '--no-live'], capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn('not allowed with', result.stderr)


class ExecutorLeaseTests(unittest.TestCase):
    def wait_for(self, predicate):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(0.02)
        self.fail('fixture did not reach expected state')

    def test_lease_lifetime_with_persistent_grandchild(self):
        for coordinator_exits in (False, True):
            with self.subTest(coordinator_exits=coordinator_exits), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                # The helper outlives the command, like ibtoold. All fixtures have
                # a bounded lifetime even if an assertion fails.
                helper = "import time,pathlib; p=pathlib.Path('stop'); end=time.monotonic()+15\nwhile not p.exists() and time.monotonic()<end: time.sleep(.02)"
                child = """
import pathlib, subprocess, sys, time
helper = subprocess.Popen([sys.executable, '-c', sys.argv[1]], close_fds=False)
pathlib.Path('ready').write_text(str(helper.pid))
end = time.monotonic() + 15
while not pathlib.Path('finish').exists() and time.monotonic() < end:
    time.sleep(.02)
"""
                coordinator = """
import fcntl, importlib.util, sys
spec = importlib.util.spec_from_file_location('project', sys.argv[1])
project = importlib.util.module_from_spec(spec)
spec.loader.exec_module(project)
with open('executor.lock', 'a') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    result = project.run_check([sys.executable, '-c', sys.argv[2], sys.argv[3]], lease_fd=lock.fileno())
sys.exit(result.returncode)
"""
                process = subprocess.Popen([sys.executable, '-B', '-c', coordinator,
                    str(Path(module.__file__).resolve()), child, helper], cwd=root)
                try:
                    self.wait_for(lambda: (root / 'ready').exists())
                    if coordinator_exits:
                        process.kill()
                        process.wait(timeout=5)
                    with (root / 'executor.lock').open('a') as probe:
                        with self.assertRaises(BlockingIOError):
                            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        (root / 'finish').touch()
                        def released():
                            try:
                                fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
                                return True
                            except BlockingIOError:
                                return False
                        self.wait_for(released)
                        os.kill(int((root / 'ready').read_text()), 0)
                    if not coordinator_exits:
                        self.assertEqual(process.wait(timeout=5), 0)
                finally:
                    (root / 'finish').touch()
                    (root / 'stop').touch()
                    if process.poll() is None:
                        process.kill()
                    process.wait(timeout=5)

    def test_guard_preserves_command_failure(self):
        with tempfile.TemporaryFile() as lock:
            result = module.run_check([sys.executable, '-c', 'raise SystemExit(7)'], lease_fd=lock.fileno())
        self.assertEqual(result.returncode, 7)


class BoundaryTests(unittest.TestCase):
    """The queue under Switchboard's external boundary: no ps, no restart script; builds stay where they are."""

    def setUp(self):
        sys.path.insert(0, str(Path(__file__).parent))
        self.addCleanup(sys.path.remove, str(Path(__file__).parent))
        from verification_queue import VerificationDeferred
        self.deferred = VerificationDeferred

    def preflight(self, load, ps, state_dir=None, since=0.0, weight=1, heavy=2, slots=(), free=500.0, pressure='normal', legacy=False):
        resources = module.host_resources
        config = {**resources.default_config(resources.HardwareProfile(64, 18)), 'maxHeavyJobs': heavy}
        with patch.multiple(resources, load_config=lambda *_: config, free_disk_gb=lambda *_: free, current_memory_pressure=lambda: pressure,
                            probe_heavy_slots=lambda *_: resources.SlotProbe(len(slots), list(slots)),
                            probe_legacy_build_lock_exclusive=lambda *_: legacy), \
             patch.object(module.platform, 'system', return_value='Darwin'), \
             patch.object(module.os, 'getloadavg', return_value=(load, 0.0, 0.0)), \
             patch.object(module.os, 'cpu_count', return_value=8), \
             patch.object(module.subprocess, 'check_output', side_effect=ps) as check, \
             patch('sys.stderr') as stderr:
            module.preflight(state_dir, since, weight)
        return check, ''.join(str(call.args[0]) for call in stderr.write.call_args_list)

    def test_load_comes_from_the_kernel_and_ps_is_optional(self):
        idle = lambda argv, **kwargs: '1 /usr/bin/python3 scripts/swift-task.py test\n2 codex xcodebuild prompt\n'
        check, note = self.preflight(1.0, idle)
        self.assertEqual([call.args[0] for call in check.call_args_list], [['ps', '-axo', 'pid,command']])
        self.assertEqual(note, '')
        for failure in (PermissionError(1, 'Operation not permitted', 'ps'), FileNotFoundError('ps'),
                        subprocess.CalledProcessError(1, ['ps'])):
            _, note = self.preflight(1.0, failure)
            self.assertIn('heavy jobs not counted', note)
            self.assertIn('build lock', note)

    def test_busy_host_defers_with_or_without_ps(self):
        two = lambda argv, **kwargs: '1 python3 scripts/swift-task.py build\n2 /usr/bin/xcodebuild -scheme x\n'
        for load in (1.0, 9.5):
            with self.assertRaisesRegex(self.deferred, 'heavy jobs 2'):
                self.preflight(load, two)

    def test_the_limits_of_this_mac_defer(self):
        idle = lambda argv, **kwargs: ''
        one = lambda argv, **kwargs: '  PID COMMAND\n    1 python3 scripts/swift-task.py build\n'
        no_ps = PermissionError(1, 'Operation not permitted', 'ps')
        slot = {'token': 'a', 'pid': 999_999}
        for state, reason in [({'free': 29.9}, 'low_disk_space'), ({'pressure': 'warn'}, 'memory_pressure: warn'),
                              ({'pressure': 'critical'}, 'memory_pressure: critical'), ({'legacy': True}, 'legacy_build_running'),
                              ({'slots': [slot, slot]}, 'heavy jobs 2, 1 more needed, limit 2'), ({'slots': [slot], 'weight': 2}, 'heavy jobs 1, 2 more needed')]:
            for ps in (idle, no_ps):
                with self.assertRaisesRegex(self.deferred, reason):
                    self.preflight(1.0, ps, **state)
        with self.assertRaisesRegex(self.deferred, 'heavy jobs 2'):
            self.preflight(1.0, one, slots=[slot])
        for state in ({'free': None}, {'pressure': 'unknown'}, {'slots': [slot]}, {'weight': 9}, {'slots': [slot, slot], 'heavy': 3}):
            self.assertEqual(self.preflight(1.0, idle, **state)[1], '')

    def test_the_build_that_holds_a_slot_is_counted_once(self):
        ps = lambda argv, **kwargs: f'{os.getpid()} python3 scripts/swift-task.py build\n'
        me = module.host_resources.process(os.getpid())
        slot = {'token': 'a', 'pid': me.pid, 'start_time': me.started}
        self.assertEqual(self.preflight(1.0, ps, slots=[slot])[1], '')
        with self.assertRaisesRegex(self.deferred, 'heavy jobs 2'):
            self.preflight(1.0, ps, slots=[{**slot, 'start_time': 1.0}])

    def test_the_app_reports_slots_and_other_jobs(self):
        no_ps = PermissionError(1, 'Operation not permitted', 'ps')
        with tempfile.TemporaryDirectory() as directory:
            def app_reports(**counts):
                (Path(directory) / 'host-directives.json').write_text(json.dumps(
                    {'schemaVersion': 1, 'appPid': os.getpid(), 'observerAliveAt': time.time(), 'heavyJobCount': 0, **counts}))
            app_reports(weightedHeavySlotsUsed=1, externalHeavyJobCount=1)
            with self.assertRaisesRegex(self.deferred, 'heavy jobs 2'):
                self.preflight(1.0, no_ps, directory)
            app_reports(weightedHeavySlotsUsed=1, externalHeavyJobCount=None)
            self.assertEqual(self.preflight(1.0, no_ps, directory)[1], '')  # Half a report: `heavyJobCount` counts.

    def test_syspolicyd_crash_loop_defers_preflight(self):
        with tempfile.TemporaryDirectory() as directory:
            reports = Path(directory) / 'reports'
            reports.mkdir()
            fixture = Path(directory) / 'last-fixture.txt'
            fixture.write_text('/tmp/suite/fake-codex\n')
            for idx in range(3):
                (reports / f'syspolicyd-2026-12-28-150{idx}00.ips').write_text('{}')
            with patch.object(module, 'DIAGNOSTIC_REPORTS_DIR', reports), \
                 patch.object(module, 'LAST_FIXTURE_FILE', fixture):
                with self.assertRaisesRegex(self.deferred, 'syspolicyd crashed 3 times.*suite/fake-codex'):
                    self.preflight(1.0, lambda argv, **kwargs: '')

    def test_high_load_alone_never_defers(self):
        one = lambda argv, **kwargs: '1 python3 scripts/swift-task.py build\n'
        for ps in (lambda argv, **kwargs: '', one):
            _, note = self.preflight(99.0, ps)
            self.assertEqual(note, '')
        _, note = self.preflight(99.0, PermissionError(1, 'Operation not permitted', 'ps'))
        self.assertIn('load 99.00, cores 8; heavy jobs not counted', note)

    def test_without_ps_the_running_app_counts_heavy_jobs(self):
        no_ps = PermissionError(1, 'Operation not permitted', 'ps')
        with tempfile.TemporaryDirectory() as directory:
            def app_reports(count, age=0.0, pid=os.getpid()):
                sampled = time.time() - age
                (Path(directory) / 'host-directives.json').write_text(json.dumps(
                    {'schemaVersion': 1, 'appPid': pid, 'observerAliveAt': sampled, 'heavyJobCount': count}))
                return sampled
            for count in (0, 1):
                app_reports(count)
                self.assertEqual(self.preflight(99.0, no_ps, directory)[1], '')
            sampled = app_reports(2)
            with self.assertRaisesRegex(self.deferred, 'heavy jobs 2'):
                self.preflight(1.0, no_ps, directory)
            # A sample from before the previous check ended may count that finished check.
            self.assertIn('not counted', self.preflight(1.0, no_ps, directory, since=sampled + 1)[1])
            for stale in (dict(age=600), dict(pid=-1)):
                app_reports(2, **stale)
                self.assertIn('not counted', self.preflight(1.0, no_ps, directory)[1])
            for invalid in (None, True, -1, '2'):
                app_reports(invalid)
                self.assertIn('not counted', self.preflight(1.0, no_ps, directory)[1])

    def test_install_under_the_boundary_leaves_the_restart_to_the_app_tool(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / 'restart-attempt.json'
            with patch.object(module.subprocess, 'run') as run, patch('sys.stderr') as stderr:
                result = module.request_restart(Path(directory), record, environ={'SWITCHBOARD_EXTERNAL_SANDBOX': '1'})
            run.assert_not_called()
            self.assertIn('request_app_restart', result['restart'])
            self.assertIn('exactly once', ''.join(str(call.args[0]) for call in stderr.write.call_args_list))
            self.assertIn('tool_required', record.read_text())
            # The recorded attempt blocks a second install from asking again.
            with self.assertRaises(FileExistsError):
                module.request_restart(Path(directory), record, environ={'SWITCHBOARD_EXTERNAL_SANDBOX': '1'})

    def test_install_outside_the_boundary_runs_the_restart_script_once(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / 'restart-attempt.json'
            for environ in ({}, {'SWITCHBOARD_EXTERNAL_SANDBOX': '0'}):
                record.unlink(missing_ok=True)
                with patch.object(module.subprocess, 'run') as run:
                    self.assertEqual(module.request_restart(Path(directory), record, environ=environ), {'restart': 'requested'})
                run.assert_called_once_with(['zsh', 'scripts/request-app-restart.sh'], cwd=Path(directory), check=True)
            with patch.object(module.subprocess, 'run') as run, self.assertRaises(FileExistsError):
                module.request_restart(Path(directory), record, environ={})
            run.assert_not_called()

class InstallLeaseTests(unittest.TestCase):
    def setUp(self):
        sys.path.insert(0, str(Path(__file__).parent))
        self.addCleanup(sys.path.remove, str(Path(__file__).parent))
        from verification_queue import VerificationQueue
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.queue = VerificationQueue(Path(self.temp.name))
        self.addCleanup(self.queue.close)

    def test_without_install_there_is_no_lease_and_take_over_displaces_nobody(self):
        self.assertIsNone(module.lease_view(self.queue, 100.0))
        self.assertIsNone(module.claim_install_lease(self.queue, 'any', 100.0, take_over=True))

    def test_failed_replacement_restores_the_previous_lease_exactly(self):
        self.queue.record_install_lease('old', 10.0)
        previous = self.queue.record_install_lease('new', 20.0, {'batch_id': 'old', 'reason': 'take_over'})
        self.assertEqual(self.queue.install_lease(30.0)['displaced'], {'batch_id': 'old', 'reason': 'take_over'})
        self.queue.restore_install_lease(previous)
        lease = self.queue.install_lease(30.0)
        self.assertEqual((lease['batch_id'], lease['installed_at'], lease['displaced'], lease['age_seconds']), ('old', 10.0, None, 20.0))
        self.queue.restore_install_lease(None)
        self.assertIsNone(self.queue.install_lease(30.0))

    def test_unknown_holder_batch_does_not_block(self):
        self.queue.record_install_lease('vanished', 10.0)
        view = module.lease_view(self.queue, 20.0)
        self.assertEqual((view['active'], view['holds'], view['expired']), (False, False, False))
        self.assertIsNone(module.claim_install_lease(self.queue, 'other', 20.0))

    def test_directives_are_fresh_only_from_a_live_recent_app(self):
        now = 1000.0
        limit = module.HOST_DIRECTIVES_FRESH_SECONDS
        for directives in ({'_restart_pending': True}, {'_app_alive': True}, {'observerAliveAt': now - limit},
                           {'_app_alive': True, 'observerAliveAt': now + limit}):
            self.assertTrue(module.is_fresh_directives(directives, now), directives)
        for directives in (None, [], {'_app_alive': False}, {'_app_alive': False, 'observerAliveAt': now},
                           {'observerAliveAt': now - limit - 1}, {'observerAliveAt': now + limit + 1},
                           {'observerAliveAt': 'now'}, {'observerAliveAt': None}, {'observerAliveAt': float('nan')}):
            self.assertFalse(module.is_fresh_directives(directives, now), directives)

    def test_pending_restart_refuses_install_even_without_a_lease(self):
        repo = Path(self.temp.name) / 'repo'
        repo.mkdir()
        self.queue.submit(dict(id='one', base='base', snapshot_id='one', checks=[dict(kind='build')]))
        batch_id = self.queue.execute_next(lambda *args: 0)['id']

        def install(directives, **options):
            module.install_batch(self.queue, repo, self.queue.root, batch_id, now=lambda: 1000.0, directives=directives, **options)

        fresh = {'_app_alive': True, '_restart_pending': True, 'observerAliveAt': 990.0}
        with self.assertRaises(module.InstallRefused) as caught:
            install(fresh)
        details = caught.exception.details
        self.assertEqual((details['state'], details['batch_id'], details['holder']), ('refused', batch_id, None))
        self.assertEqual(details['reason'], str(caught.exception))
        self.assertNotIn('\n', details['reason'])
        self.assertTrue(details['options'])
        # Past the guard, the fixture batch stops at its missing build.
        for directives, options in ((fresh, {'take_over': True}), (dict(fresh, observerAliveAt=800.0), {}),
                                    (dict(fresh, _restart_pending=False), {}), (None, {})):
            with self.assertRaisesRegex(ValueError, 'no archived native build'):
                install(directives, **options)

    def test_take_over_flag_is_opt_in(self):
        parser_help = subprocess.run([sys.executable, '-B', str(Path(module.__file__)), 'install', '--help'],
                                     capture_output=True, text=True).stdout
        self.assertIn('--take-over', parser_help)


class ReleaseSlotCLIContractTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        from verification_queue import VerificationQueue
        self.queue = VerificationQueue(self.temp.name)
        self.addCleanup(self.queue.close)
        self.req_a = {'antigravityConversation': 'conv-a'}
        self.req_b = {'claudeSession': 'sess-b'}
        self.active_directives = {'schemaVersion': 1, '_app_alive': True, '_observer_active': True, '_restart_pending': False}
        self.restart_directives = {'schemaVersion': 1, '_app_alive': True, '_observer_active': True, '_restart_pending': True}

    def test_wait_without_observer_returns_exit_2_deferred(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=100.0)
        with patch.object(module, 'emit') as emitted:
            code = module.handle_wait(self.queue, Path(self.temp.name), 'Task B', False, self.req_b, None, 105.0)
        self.assertEqual(code, 2)
        self.assertEqual(emitted.call_args[0][0]['state'], 'deferred_no_observer')
        self.assertEqual(self.queue.waitlist(), [])

    def test_wait_with_observer_enqueues_and_returns_exit_0(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=100.0)
        with patch.object(module, 'emit') as emitted:
            code = module.handle_wait(self.queue, Path(self.temp.name), 'Task B', False, self.req_b, self.active_directives, 105.0)
        self.assertEqual(code, 0)
        self.assertEqual(emitted.call_args[0][0]['state'], 'queued')
        self.assertEqual(emitted.call_args[0][0]['position'], 1)

    def test_wait_non_live_defers_only_while_restart_pending(self):
        with patch.object(module, 'emit') as emitted:
            code = module.handle_wait(self.queue, Path(self.temp.name), 'Web check', True, self.req_b, self.restart_directives, 105.0)
        self.assertEqual(code, 0)
        self.assertEqual(emitted.call_args[0][0]['state'], 'queued_non_live')
        self.assertEqual(len(self.queue.waitlist('non_live')), 1)
        with patch.object(module, 'emit') as emitted:
            code = module.handle_wait(self.queue, Path(self.temp.name), 'Web check', True, self.req_b, self.active_directives, 110.0)
        self.assertEqual(code, 0)
        self.assertEqual(emitted.call_args[0][0]['state'], 'ready')
        self.assertEqual(self.queue.waitlist('non_live'), [])

    def test_run_returns_exit_2_when_slot_held_or_restart_pending(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=100.0)
        self.queue.submit(dict(id='b-live', base='base', snapshot_id='s1', checks=[dict(kind='build')], needs_live=True), requester=self.req_b)
        with patch.object(module, 'emit') as emitted:
            code = module.handle_run(self.queue, Path(self.temp.name), Path(self.temp.name), False, self.req_b, self.active_directives, 105.0)
        self.assertEqual(code, 2)
        self.assertEqual(emitted.call_args[0][0]['state'], 'queued_for_slot')
        with patch.object(module, 'emit') as emitted:
            code = module.handle_run(self.queue, Path(self.temp.name), Path(self.temp.name), False, self.req_a, self.restart_directives, 106.0)
        self.assertEqual(code, 2)
        self.assertEqual(emitted.call_args[0][0]['state'], 'queued_for_restart')

    def test_reserved_slot_pauses_ttl_and_blocks_reclaim_during_restart_pending(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=100.0)
        entry, pos = self.queue.enqueue_waitlist(self.req_b, 'Task B', kind='live', now=105.0, directives=self.active_directives)
        self.assertEqual(pos, 1)
        self.queue.release_slot_cmd(requester=self.req_a, now=110.0, directives=self.active_directives)
        reserved = self.queue.release_slot(now=110.0)
        self.assertEqual(reserved['stage'], 'reserved')
        self.assertEqual(reserved['reserved_entry_id'], entry['id'])
        # Even well past original reserved TTL, restart_pending blocks reclaim and pauses TTL.
        self.assertIsNone(self.queue.reclaim_reason(reserved, now=1000.0, directives=self.restart_directives))
        with patch.object(module, 'emit') as emitted:
            code = module.handle_wait(self.queue, Path(self.temp.name), 'Task B', False, self.req_b, self.restart_directives, 500.0)
        self.assertEqual(code, 0)
        payload = emitted.call_args[0][0]
        self.assertEqual(payload['state'], 'queued')
        self.assertEqual(payload['position'], 1)
        self.assertTrue(payload['restart_pending'])
        paused = self.queue.release_slot(now=500.0)
        self.assertGreater(paused['expires_at'], 500.0)


class Wave2CLITests(unittest.TestCase):
    def setUp(self):
        sys.path.insert(0, str(Path(__file__).parent))
        self.addCleanup(sys.path.remove, str(Path(__file__).parent))
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        from verification_queue import VerificationQueue
        self.queue = VerificationQueue(self.temp.name)
        self.addCleanup(self.queue.close)
        self.req_a = {'antigravityConversation': 'conv-a'}
        self.req_b = {'claudeSession': 'sess-b'}

    def test_compact_status_stays_under_6000_utf8_bytes_with_500_cyrillic_records_and_preserves_pinned(self):
        import json as _json
        now = 1_800_000_000.0
        long_title = 'Кириллический заголовок задачи верификации ' * 4  # >160 chars
        long_blocker = 'Ошибка проверки сборки и тестов в кириллице ' * 25  # >1 KB
        # Populate 500 tasks + 500 batches directly for speed.
        with self.queue.transaction():
            for i in range(500):
                tid = f'task-{i:04d}'
                bid = f'batch-{i:04d}'
                status = 'failed' if i < 495 else 'awaiting_live'
                spec = {'id': tid, 'title': f'{tid}: {long_title}', 'base': 'a' * 40, 'snapshot_id': f's{i}',
                        'checks': [{'kind': 'build', 'filters': []}], 'dependencies': [], 'restrictions': {},
                        'toolchain': {}, 'needs_live': i >= 495}
                bspec = {'id': bid, 'task_ids': [tid], 'checks': [{'kind': 'build', 'filters': []}], 'needs_live': i >= 495}
                self.queue.db.execute('INSERT INTO tasks (id,fingerprint,spec,status,batch_id,created,detail) VALUES (?,?,?,?,?,?,?)',
                                      (tid, f'fp{i}', _json.dumps(spec), status, bid, now + i, long_blocker))
                self.queue.db.execute('INSERT INTO batches VALUES (?,?,?,?,?)',
                                      (bid, _json.dumps(bspec), status, now + i, long_blocker))
                if i == 497:
                    self.queue.db.execute('INSERT INTO task_requesters VALUES (?,?)',
                                          (tid, _json.dumps(self.req_a, sort_keys=True, separators=(',', ':'))))
            self.queue._write_slot_row_tx((
                'slot-1', 2, _json.dumps(self.req_a, sort_keys=True, separators=(',', ':')),
                 long_title, 'batch-0497', None, 'awaiting_install', now, now, now + 600, None))
        out = module.compact_status_output(self.queue, now=now + 600, requester=self.req_a,
                                           directives={'_observer_active': True, '_restart_pending': False},
                                           install_lease=module.lease_view(self.queue, now + 600))
        serialized = _json.dumps(out, indent=2, ensure_ascii=False, default=str).encode('utf-8')
        self.assertLessEqual(len(serialized), 6000)
        self.assertEqual(out['compactVersion'], 1)
        self.assertEqual(out['view'], 'compact')
        self.assertIn('--full', out['full_command'])
        self.assertTrue(out['status_file'].endswith('status.json'))
        # Pinned task and batch of the calling requester + slot batch must be preserved.
        self.assertIn('batch-0497', [b['id'] for b in out['active_batches']])
        self.assertIn('task-0497', [t['id'] for t in out['active_tasks']])
        self.assertEqual((out['active_train'], out['base_health']), (None, None))
        self.assertFalse(set(module.TASK_TRAIN_FIELDS) & set(out['active_tasks'][0]))
        # The same queue with a full train and long texts stays within the limit too.
        train_tasks = [f'task-{i:04d}' for i in range(495, 500)]
        with self.queue.transaction():
            self.queue.db.execute('INSERT INTO train_runs (id,state,base_head_sha,batch_id,task_ids_json,detail,created_at,updated_at) '
                                  'VALUES (?,?,?,?,?,?,?,?)', ('train-1', 'awaiting_install', 'a' * 40, 'batch-0497', _json.dumps(train_tasks),
                                                               long_blocker, now, now))
            self.queue.db.execute('INSERT INTO base_health VALUES (?,?,?,?)', ('a' * 40, 'base_broken', now, long_blocker))
        out = module.compact_status_output(self.queue, now=now + 600, requester=self.req_a)
        self.assertLessEqual(module.serialized_utf8_len(out), 6000)
        self.assertEqual((out['active_train']['id'], out['active_train']['state']), ('train-1', 'awaiting_install'))
        self.assertEqual(out['base_health']['status'], 'base_broken')
        self.assertIn('batch-0497', [b['id'] for b in out['active_batches']])
        # status.json stays full schemaVersion: 1.
        status_file = _json.loads((Path(self.temp.name) / 'status.json').read_text())
        self.assertEqual(status_file['schemaVersion'], 1)
        self.assertEqual(len(status_file['tasks']), 500)
        # Detail views work for single batch/task.
        b_detail = module.batch_detail_output(self.queue, 'batch-0497', now=now + 600)
        self.assertEqual(b_detail['view'], 'batch')
        self.assertEqual(b_detail['batch']['id'], 'batch-0497')
        t_detail = module.task_detail_output(self.queue, 'task-0497', now=now + 600)
        self.assertEqual(t_detail['view'], 'task')
        self.assertEqual(t_detail['task']['id'], 'task-0497')

    def test_submit_files_security_validation(self):
        repo = Path(self.temp.name) / 'repo'
        repo.mkdir()
        subprocess.run(['git', '-C', str(repo), 'init', '-q'], check=True)
        (repo / '.gitignore').write_text('ignored.log\n')
        (repo / 'ignored.log').write_text('ignore me\n')
        (repo / '.env').write_text('SECRET=1\n')
        (repo / '.env.local').write_text('SECRET=2\n')
        (repo / '.env.example').write_text('EXAMPLE=1\n')
        (repo / 'ok.txt').write_text('ok\n')
        outside = Path(self.temp.name) / 'outside.txt'
        outside.write_text('nope\n')
        os.symlink(outside, repo / 'escape_link')
        os.symlink('ok.txt', repo / 'safe_link')

        for bad in ('/etc/passwd', '../outside.txt', '*.py', 'src/*.swift', 'docs/note.md', '.build/x',
                    'build/Switchboard.app', '.git/HEAD', '.env', '.env.local', 'sub/.env.production',
                    'escape_link', 'safe_link', 'ignored.log', ''):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                module.validate_submit_file(repo, bad)
        self.assertEqual(module.validate_submit_file(repo, '.env.example'), '.env.example')
        self.assertEqual(module.validate_submit_file(repo, './ok.txt'), 'ok.txt')

    def test_wait_worktree_validation_and_nonfatal_fetch(self):
        repo = Path(self.temp.name) / 'repo'
        other = Path(self.temp.name) / 'other'
        wt = Path(self.temp.name) / 'wt'
        for r in (repo, other):
            r.mkdir()
            subprocess.run(['git', '-C', str(r), 'init', '-q'], check=True)
            subprocess.run(['git', '-C', str(r), 'config', 'user.name', 'T'], check=True)
            subprocess.run(['git', '-C', str(r), 'config', 'user.email', 't@l'], check=True)
            (r / 'f.txt').write_text('hi\n')
            subprocess.run(['git', '-C', str(r), 'add', '.'], check=True)
            subprocess.run(['git', '-C', str(r), 'commit', '-qm', 'init'], check=True)
        subprocess.run(['git', '-C', str(repo), 'worktree', 'add', '-q', str(wt), '-b', 'wt-branch'], check=True)
        self.assertEqual(module.validate_worktree(repo, wt), wt.resolve())
        with self.assertRaises(ValueError):
            module.validate_worktree(repo, other)
        # Non-fatal fetch failure still returns state='acquired' with head and fetch_error.
        with patch.object(module, 'emit') as emitted:
            code = module.handle_wait(self.queue, repo, 'WT Task', False, self.req_a, None, 100.0, worktree=wt, fetch=True)
        self.assertEqual(code, 0)
        payload = emitted.call_args[0][0]
        self.assertEqual(payload['state'], 'acquired')
        self.assertIn('fetch_error', payload)
        self.assertEqual(payload['worktree'], str(wt.resolve()))
        self.assertEqual(len(payload['head']), 40)

    def test_publish_message_validation(self):
        with self.assertRaises(ValueError):
            module.publish_batch(self.queue, Path(self.temp.name), Path(self.temp.name), 'b1', None, '0' * 40, 'main', message=None)
        with self.assertRaises(ValueError):
            module.publish_batch(self.queue, Path(self.temp.name), Path(self.temp.name), 'b1', Path('m.json'), '0' * 40, 'main', message='hi')


class LocalSyncNoteTests(unittest.TestCase):
    def note(self, result):
        with patch('sys.stderr') as stderr:
            module._apply_local_sync_note(result, 'main')
        return result['note'], ''.join(str(call.args[0]) for call in stderr.write.call_args_list)

    def test_only_a_confirmed_sync_claims_a_fast_forward(self):
        for state in ('synced', 'fast_forwarded'):
            note, printed = self.note({'local_sync': {'state': state, 'head': 'a' * 40}})
            self.assertEqual(note, 'Local branch already fast-forwarded; do NOT run git reset --hard.')
            self.assertEqual(printed, '')
        for result in ({}, {'local_sync': {'state': 'other'}}):
            note, _ = self.note(result)
            self.assertIn('unknown', note)
            self.assertNotIn('already fast-forwarded', note)

    def test_blocked_sync_reports_the_reason_and_a_safe_recovery(self):
        note, printed = self.note({'local_sync': {'state': 'blocked', 'reason': 'local edits overlap'}})
        for expected in ('NOT fast-forwarded', 'local edits overlap', 'git fetch origin main', 'git merge --ff-only origin/main'):
            self.assertIn(expected, note)
        self.assertNotIn('already fast-forwarded', note)
        self.assertEqual(printed.strip(), note)

    def test_blocked_sync_with_diagnostics_surfaces_conflicting_files_and_sync_local(self):
        note, printed = self.note({'local_sync': {
            'state': 'blocked',
            'reason': 'Local branch main is 3 commit(s) behind abcdef123456',
            'behind_commits': 3,
            'conflicting_files': ['CHANGELOG.md'],
            'already_published_files': ['a.swift', 'b.swift'],
            'stale_changelog_fragments': ['changelog.d/e4-abc.md'],
        }})
        for expected in ('3 commit(s) behind', 'conflicting dirty file(s): CHANGELOG.md',
                         '2 dirty file(s) already match published commits', '1 stale changelog.d/ fragment(s)',
                         'verify-project.py sync-local --branch main', 'do NOT run git reset --hard'):
            self.assertIn(expected, note)
        self.assertEqual(printed.strip(), note)


class SlotReclaimTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        import verification_queue
        self.vq = verification_queue
        self.queue = verification_queue.VerificationQueue(self.temp.name)
        self.addCleanup(self.queue.close)
        self.req_a = {'antigravityConversation': 'conv-a'}
        self.req_b = {'claudeSession': 'sess-b'}

    def directives(self, *busy, **extra):
        return {'_app_alive': True, '_observer_active': True, '_restart_pending': False, 'busyChatRequesters': list(busy), **extra}

    def live_batch(self, name, requester):
        self.queue.submit(dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')], needs_live=True), requester=requester)
        return self.queue.execute_next(lambda *args: 0, caller_requester=requester)['id']

    def held(self):
        """Chat A holds the slot from t=100 with its own batch; chat B has a batch that waits for the live check."""
        self.queue.acquire_slot(self.req_a, 'Task A', now=100.0)
        first = self.live_batch('first', self.req_a)
        second = self.live_batch('second', self.req_b)
        self.queue.advance_slot_stage(first, 'awaiting_install', now=100.0)
        return first, second

    def test_expired_slot_is_reclaimed_without_a_flag_and_keeps_the_install_lease(self):
        first, second = self.held()
        self.queue.record_install_lease(first, 100.0)
        slot = self.queue.check_slot_ownership(second, requester=self.req_b, now=100.0 + 10 * 60)
        self.assertEqual((slot['batch_id'], slot['holder_requester'], slot['displaced']['reason']), (second, self.req_b, 'expired'))
        self.assertEqual(self.queue.status('first')['status'], 'blocked')
        self.assertEqual(self.queue.install_lease(800.0)['batch_id'], first)
        with self.assertRaises(self.vq.SlotDisplaced):
            self.queue.check_slot_ownership(first, requester=self.req_a, now=800.0)

    def test_orphaned_slot_needs_the_flag_and_a_confirmed_idle_holder(self):
        first, second = self.held()
        idle = self.directives(self.req_b)
        for claim, directives in ((False, idle), (True, None), (True, self.directives(self.req_a)),
                                  (True, dict(idle, _observer_active=False)), (True, dict(idle, busyChatRequesters=None))):
            with self.subTest(claim=claim, directives=directives), self.assertRaises(self.vq.SlotDisplaced):
                self.queue.check_slot_ownership(second, requester=self.req_b, now=110.0, directives=directives, claim_expired=claim)
        self.assertEqual(self.queue.release_slot(110.0)['batch_id'], first)
        slot = self.queue.check_slot_ownership(second, requester=self.req_b, now=110.0, directives=idle, claim_expired=True)
        self.assertEqual((slot['batch_id'], slot['displaced']['reason']), (second, 'orphaned'))

    def test_building_pending_restart_and_unknown_holder_are_refused(self):
        slot = dict(stage='building', expires_at=None, holder_requester=self.req_a)
        reason = lambda slot, now, directives=None: self.queue.reclaim_reason(slot, now, directives or self.directives(), True)
        self.assertIsNone(reason(slot, 1e9))
        waiting = dict(slot, stage='awaiting_restart', expires_at=200.0)
        self.assertIsNone(reason(waiting, 1e9, self.directives(_restart_pending=True)))
        self.assertEqual(reason(waiting, 200.0), 'expired')
        self.assertEqual(reason(waiting, 150.0), 'orphaned')
        self.assertIsNone(reason(dict(waiting, holder_requester=None), 150.0))
        # One shared session key is enough to call the holder busy.
        both = dict(waiting, holder_requester={**self.req_a, 'codexThread': 'thread'})
        self.assertIsNone(reason(both, 150.0, self.directives(self.req_a)))

    def test_same_batch_reclaim_transfers_the_holder_without_blocking(self):
        first, _ = self.held()
        slot = self.queue.check_slot_ownership(first, requester=self.req_b, now=110.0, directives=self.directives(), claim_expired=True)
        self.assertEqual((slot['batch_id'], slot['holder_requester'], slot['stage']), (first, self.req_b, 'awaiting_install'))
        self.assertEqual(self.queue.status('first')['status'], 'awaiting_live')

    def test_wait_and_release_slot_claim_an_orphaned_slot(self):
        first, _ = self.held()
        self.queue.record_install_lease(first, 100.0)
        with self.assertRaises(self.vq.SlotDisplaced):
            self.queue.release_slot_cmd(requester=self.req_b, now=110.0, directives=self.directives())
        self.assertEqual(self.queue.acquire_slot(self.req_b, 'B', now=110.0, directives=self.directives())['state'], 'queued')
        acquired = self.queue.acquire_slot(self.req_b, 'B', now=111.0, directives=self.directives(), claim_expired=True)
        self.assertEqual((acquired['state'], acquired['displaced']['batch_id']), ('acquired', first))
        self.assertEqual(self.queue.waitlist(), [])
        self.assertEqual(self.queue.install_lease(111.0)['batch_id'], first)
        released = self.queue.release_slot_cmd(requester=self.req_a, now=112.0, directives=self.directives(), claim_expired=True)
        self.assertEqual((released['state'], released['next_slot']), ('reclaimed', None))

    def test_install_checks_the_install_lease_before_it_displaces_the_holder(self):
        first, second = self.held()
        self.queue.record_install_lease(first, 100.0)
        with self.assertRaises(module.InstallRefused):
            module.install_batch(self.queue, Path(self.temp.name), self.queue.root, second, now=lambda: 110.0,
                                 requester=self.req_b, directives=self.directives(), claim_expired=True)
        self.assertEqual(self.queue.release_slot(110.0)['batch_id'], first)
        self.assertEqual(self.queue.status('first')['status'], 'awaiting_live')

    def test_commands_offer_the_flag(self):
        with patch('sys.stdout') as stdout:
            for command in ('wait', 'release-slot', 'install', 'confirm-live', 'publish'):
                stdout.reset_mock()
                with patch.object(sys, 'argv', ['verify-project.py', command, '--help']), self.assertRaises(SystemExit):
                    module.main()
                self.assertIn('--claim-expired', ''.join(str(call.args[0]) for call in stdout.write.call_args_list), command)


class BatchTargetTests(unittest.TestCase):
    A, B = {'claudeSession': 'a'}, {'claudeSession': 'b'}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        from verification_queue import VerificationQueue
        self.queue = VerificationQueue(self.temp.name)
        self.addCleanup(self.queue.close)

    def batch(self, name, requester, needs_live=True):
        self.queue.submit(dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')], needs_live=needs_live), requester=requester)
        return self.queue.execute_next(lambda *args: 0, caller_requester=requester)['id']

    def cli(self, *args):
        env = {k: v for k, v in os.environ.items() if k not in ('ANTIGRAVITY_CONVERSATION_ID', 'CODEX_THREAD_ID')}
        env.update(SWITCHBOARD_AGENT_KIND='claude', CLAUDE_CODE_SESSION_ID='a')
        return subprocess.run([sys.executable, '-B', str(Path(module.__file__).resolve()), '--state-dir', self.temp.name, *args],
                              capture_output=True, text=True, env=env)

    def test_latest_is_the_newest_fitting_batch_of_the_caller(self):
        latest = lambda action, requester: module.resolve_batch_id(self.queue, action, None, True, requester, time.time())
        live, verified = self.batch('live', self.A), self.batch('verified', self.A, needs_live=False)
        other = self.batch('other', self.B)
        self.assertEqual([latest(action, self.A) for action in ('install', 'confirm-live', 'publish')], [verified, live, verified])
        self.assertEqual(latest('confirm-live', self.B), other)
        for action, requester in (('publish', self.B), ('install', None), ('confirm-live', {'claudeSession': 'c'})):
            with self.assertRaisesRegex(ValueError, 'has no batch'):
                latest(action, requester)
        # The slot makes a batch the caller's own, whoever submitted it.
        self.queue.acquire_slot({'claudeSession': 'c'}, 'C', batch_id=other)
        self.assertEqual(latest('confirm-live', {'claudeSession': 'c'}), other)

    def test_a_command_takes_either_a_batch_or_latest(self):
        for command in (['install'], ['confirm-live', '--note', 'ok'], ['publish', '--expected-remote-base', 'x']):
            for extra in ([], ['some-batch', '--latest']):
                result = self.cli(*command, *extra)
                self.assertEqual((result.returncode, 'takes either BATCH_ID or --latest' in result.stderr), (1, True), result.stderr)
            self.assertIn('this chat has no batch', self.cli(*command, '--latest').stderr)
        # An option before the batch, and `--note` as another name of `--check`.
        batch = self.batch('live', self.A)
        self.assertIn('requires every task verified', self.cli('publish', '--expected-remote-base', 'x', batch).stderr)
        self.assertIn('does not hold the active install lease', self.cli('confirm-live', '--latest', '--note', 'ok').stderr)

    def test_outputs_name_their_batch(self):
        self.queue.submit(dict(id='plain', base='base', snapshot_id='plain', checks=[dict(kind='build')]), requester=self.A)
        runner = lambda *args: 0
        runner.resolve_identity = None
        with patch.object(module, 'make_runner', return_value=runner):
            code, payload = module.handle_run(self.queue, Path(self.temp.name), Path(self.temp.name), False, self.A, None, time.time(), emit_output=False)
        self.assertEqual((code, payload['batch_id']), (0, payload['id']))
        self.assertEqual(json.loads(self.cli('status', '--batch', payload['id']).stdout)['batch_id'], payload['id'])


class CancelTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        from verification_queue import VerificationQueue
        self.queue = VerificationQueue(self.temp.name)
        self.addCleanup(self.queue.close)

    def cli(self, *args):
        result = subprocess.run([sys.executable, '-B', str(Path(module.__file__).resolve()), '--state-dir', self.temp.name, 'cancel', *args],
                                capture_output=True, text=True)
        return result, json.loads(result.stdout)

    def submit(self, name, **extra):
        self.queue.submit(dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')], **extra))

    def test_cancel_accepts_a_batch_id_and_frees_its_slot_and_lease(self):
        now = time.time()
        self.queue.acquire_slot(None, 'Live', now=now)
        self.submit('live', needs_live=True)
        batch_id = self.queue.execute_next(lambda *args: 0)['id']
        self.queue.advance_slot_stage(batch_id, 'awaiting_restart', now=now)
        self.queue.record_install_lease(batch_id, now)
        result, payload = self.cli(batch_id, '--reason', 'superseded')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(payload, {'state': 'cancelled', 'kind': 'batch', 'batch_id': batch_id,
                                   'tasks': [{'id': 'live', 'status': 'cancelled'}]})
        self.assertIn('superseded', self.queue.status('live')['detail'])
        self.assertEqual(self.queue.batch(batch_id)['status'], 'cancelled')
        self.assertIsNone(self.queue.release_slot(now))
        self.assertIsNone(self.queue.install_lease(now))

    def test_cancel_by_task_id_records_the_reason(self):
        self.submit('one')
        result, payload = self.cli('one', '--reason', 'not needed')
        self.assertEqual((result.returncode, payload['status']), (0, 'cancelled'))
        self.assertIn('not needed', payload['detail'])

    def test_running_and_published_batches_are_refused(self):
        for status in ('running', 'published'):
            self.submit(status)
            batch_id = self.queue.plan_batch()['id']
            self.queue.db.execute('UPDATE tasks SET status=? WHERE id=?', (status, status))
            result, payload = self.cli(batch_id)
            self.assertEqual((result.returncode, payload['state'], payload['tasks']), (1, 'refused', [status]))
            self.assertIn(status, payload['reason'])
            self.assertEqual(self.queue.batch(batch_id)['status'], 'planned')

    def test_unknown_id_is_a_structured_error(self):
        result, payload = self.cli('missing')
        self.assertEqual((result.returncode, payload['state'], payload['id']), (1, 'not_found', 'missing'))
        self.assertTrue(payload['reason'])
        self.assertEqual(result.stderr.strip(), 'verify-project: ' + payload['reason'])

    def test_cancel_does_not_free_the_slot_of_another_chat(self):
        self.submit('one')
        batch_id = self.queue.plan_batch()['id']
        self.queue.acquire_slot({'claudeSession': 'other'}, 'Other', now=100.0)
        self.queue.cancel_batch(batch_id, now=101.0)
        self.assertEqual(self.queue.release_slot(101.0)['holder_title'], 'Other')

    def test_a_cancelled_batch_is_not_published(self):
        self.submit('one')
        batch_id = self.queue.execute_next(lambda *args: 0)['id']
        self.queue.cancel_batch(batch_id)
        with self.assertRaisesRegex(ValueError, 'is cancelled'):
            module.publish_batch(self.queue, Path(self.temp.name), Path(self.temp.name), batch_id, None, '0' * 40, message='hi')


class AttemptRecordTests(unittest.TestCase):
    def test_attempt_records_are_replaced_atomically(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / 'install-attempt.json'
            module.write_attempt_atomic(record, {'state': 'installing'})
            self.assertEqual(module.previous_attempts(record), 1)
            module.write_attempt_atomic(record, {'state': 'installed', 'attempts': 2})
            self.assertEqual(module.previous_attempts(record), 2)
            with patch.object(module.os, 'replace', side_effect=OSError('disk')), self.assertRaises(OSError):
                module.write_attempt_atomic(record, {'state': 'installing'})
            self.assertEqual(json.loads(record.read_text())['state'], 'installed')
            self.assertEqual(os.listdir(directory), [record.name])

    def test_reinstall_may_request_the_restart_again(self):
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / 'restart-attempt.json'
            for environ, state in (({'SWITCHBOARD_EXTERNAL_SANDBOX': '1'}, 'tool_required'), ({}, 'requested')):
                with patch.object(module.subprocess, 'run'), patch('sys.stderr'):
                    module.request_restart(Path(directory), record, environ=environ, allow_overwrite=True)
                self.assertEqual(json.loads(record.read_text())['state'], state)


class ChangelogFragmentTests(unittest.TestCase):
    """submit, submit-files and publish with real Git and a local bare remote; no check runs."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo, self.remote = Path(self.temp.name) / 'repo', Path(self.temp.name) / 'remote.git'
        subprocess.run(['git', 'init', '-q', '--bare', str(self.remote)], check=True)
        subprocess.run(['git', 'init', '-q', '-b', 'main', str(self.repo)], check=True)
        for pair in (('user.name', 'T'), ('user.email', 't@l')):
            self.git('config', *pair)
        self.git('remote', 'add', 'origin', str(self.remote))
        for path, text in {'.gitignore': '.build/\nbuild/\n', 'a.txt': 'base\n', 'CHANGELOG.md': '# Changelog\n\n## [Unreleased]\n\n- Old.\n'}.items():
            (self.repo / path).write_text(text)
        self.git('add', '.')
        self.git('commit', '-qm', 'init')
        self.git('push', '-q', 'origin', 'main')
        self.base = self.git('rev-parse', 'HEAD')
        from verification_queue import VerificationQueue
        self.state = self.repo / '.build/verification'
        self.queue = VerificationQueue(self.state)
        self.addCleanup(self.queue.close)
        self.enterContext(patch.object(module, 'fingerprint', return_value={}))

    def git(self, *args):
        return subprocess.run(['git', '-C', str(self.repo), *args], check=True, capture_output=True, text=True).stdout.strip()

    def write(self, files):
        for path, text in files.items():
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text(text)

    def submit_files(self, *files):
        argv = ['verify-project.py', '--repo', str(self.repo), '--state-dir', str(self.state), 'submit-files', '--title', 'Task', '--base', self.base,
                '--verification-tests', '--files', *files]
        with patch.object(sys, 'argv', argv), patch.object(module, 'emit') as emitted:
            module.main()
        return emitted.call_args[0][0]['id']

    def submit(self, name, files):
        """The files as a patch through `submit`; the working tree is clean again afterwards."""
        self.write(files)
        source = Path(self.temp.name) / (name + '.patch')
        source.write_bytes(module.generate_files_patch(self.repo, self.base, list(files)))
        self.git('checkout', '-q', '--', '.')
        self.git('clean', '-qfd')
        return module.submit_task_object(self.queue, self.repo, self.state, dict(id=name, base=self.base, patch=str(source), checks=[dict(kind='verification-tests')]))

    def publish(self, message='Publish it', **kwargs):
        from verification_snapshot import create_snapshot
        batch = self.queue.execute_next(lambda *args: 0)
        directory = self.state / 'batches' / batch['id']
        manifest = create_snapshot(self.repo, self.base, batch['spec']['tasks'], directory / 'snapshot')
        with patch('sys.stderr'):
            result = module.publish_batch(self.queue, self.repo, self.state, batch['id'], expected_base=self.base, message=message, **kwargs)
        self.assertEqual(json.loads((directory / 'publication-attempt.json').read_text())['plan'], result['plan'])
        self.assertEqual((result['state'], result['local_sync']['state']), ('published', 'synced'))
        self.assertEqual(self.git('ls-remote', 'origin', 'refs/heads/main').split()[0], result['plan']['head'])
        return manifest, result['plan']

    def test_a_fragment_is_published_as_a_changelog_line(self):
        self.submit('one', {'a.txt': 'new\n', 'changelog.d/e4-abc.md': '- New.\n'})
        manifest, plan = self.publish()
        self.assertEqual(self.git('diff', '--name-only', self.base, plan['head']).split(), ['CHANGELOG.md', 'a.txt'])
        self.assertEqual((self.repo / 'CHANGELOG.md').read_text(), '# Changelog\n\n## [Unreleased]\n\n- New.\n\n- Old.\n')
        self.assertEqual(self.queue.status('one')['status'], 'published')
        # The installed bundle was built from the snapshot, before folding.
        bundle = Path(self.temp.name) / 'App.app'
        self.write({str(bundle / 'Contents/Resources/build-info.json'): json.dumps({'commit': manifest['commit'], 'dirty': False})})
        self.assertNotEqual(manifest['tree'], plan['tree'])
        self.assertTrue(module.bundle_contains(self.repo, bundle, plan['head']))

    def test_two_fragment_tasks_publish_in_one_batch(self):
        self.submit('one', {'changelog.d/bb.md': '- B.\n'})
        self.submit('two', {'a.txt': 'new\n', 'changelog.d/aa.md': '- A.\n'})
        messages = Path(self.temp.name) / 'messages.json'
        messages.write_text(json.dumps({'one': 'First', 'two': 'Second'}))
        _, plan = self.publish(message=None, messages_path=messages)
        self.assertEqual(len(plan['commits']), 2)
        self.assertEqual(self.git('log', '--format=%s', '-2'), 'Second\nFirst')
        self.assertIn('- A.\n\n- B.\n\n- Old.\n', (self.repo / 'CHANGELOG.md').read_text())

    def test_self_healing_publication_without_fragments_is_unchanged(self):
        # Stage E2.2 publishes one verified candidate with `publish BATCH --message TITLE --expected-remote-base BASE`.
        self.submit('autonomy-fix', {'a.txt': 'fixed\n', 'CHANGELOG.md': '# Changelog\n\n## [Unreleased]\n\n- Fixed.\n\n- Old.\n'})
        manifest, plan = self.publish()
        self.assertEqual((plan['tree'], plan['commits'][0]['tree']), (manifest['tree'], manifest['tasks'][0]['tree']))
        self.assertEqual(self.git('rev-parse', plan['head'] + '^{tree}', plan['head'] + '^').split(), [manifest['tree'], self.base])

    def test_submit_files_takes_a_valid_fragment(self):
        self.write({'a.txt': 'new\n', 'changelog.d/e4-abc.md': '- New.\n'})
        self.assertEqual(self.queue.status(self.submit_files('a.txt', 'changelog.d/e4-abc.md'))['status'], 'queued')

    def commit(self, message, files, repo=None):
        """A commit of `files`, including ignored ones; a Path makes a symlink."""
        repo = repo or self.repo
        for path, content in files.items():
            target = repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            if isinstance(content, Path):
                target.symlink_to(content)
            else:
                target.write_text(content)
        subprocess.run(['git', '-C', str(repo), 'add', '-Af', '--', *files], check=True)
        subprocess.run(['git', '-C', str(repo), 'commit', '-q', '--allow-empty-message', '-m', message], check=True)

    def submit_commits(self, commit_range, *args, checks=('--verification-tests',)):
        argv = ['verify-project.py', '--repo', str(self.repo), '--state-dir', str(self.state), 'submit-commits', '--range=' + commit_range, *checks, *args]
        with patch.object(sys, 'argv', argv), patch.object(module, 'emit') as emitted:
            module.main()
        return emitted.call_args[0][0]

    def stack_worktree(self):
        worktree = Path(self.temp.name) / 'stack'
        self.git('worktree', 'add', '-q', '-b', 'stack', str(worktree), self.base)
        self.commit('First\n\nWhy it matters.', {'a.txt': 'one\n', 'changelog.d/bb.md': '- B.\n'}, worktree)
        self.commit('Second', {'a.txt': 'one\ntwo\n', 'b [1].txt': 'new\n'}, worktree)
        self.commit('Third', {'a.txt': 'three\n', 'changelog.d/aa.md': '- A.\n'}, worktree)
        return worktree

    def test_a_commit_stack_is_verified_once_and_published_as_separate_commits(self):
        worktree = self.stack_worktree()
        response = self.submit_commits(self.base + '..HEAD', '--worktree', str(worktree))
        ids = [task['id'] for task in response['tasks']]
        self.assertEqual([task['title'] for task in response['tasks']], ['First', 'Second', 'Third'])
        self.assertEqual([self.queue.status(task_id)['spec']['dependencies'] for task_id in ids], [[], ids[:1], ids[1:2]])
        repeated = self.submit_commits('main..stack')
        self.assertTrue(repeated['deduplicated'])
        self.assertEqual([task['id'] for task in repeated['tasks']], ids)

        manifest, plan = self.publish(message=None)
        self.assertEqual([task['id'] for task in manifest['tasks']], ids)
        self.assertEqual(manifest['tree'], self.git('rev-parse', 'stack^{tree}'))
        self.assertEqual(self.git('log', '--reverse', '--format=%B%x00', f'{self.base}..main').replace('\n\0', '\0').split('\0')[:-1],
                         ['First\n\nWhy it matters.', '\nSecond', '\nThird'])
        self.assertEqual(self.git('rev-list', '--count', '--merges', f'{self.base}..main'), '0')
        first, second, third = (commit['commit'] for commit in plan['commits'])
        self.assertEqual(self.git('show', first + ':a.txt'), 'one')
        self.assertEqual(self.git('show', second + ':a.txt'), 'one\ntwo')
        self.assertEqual(self.git('diff', '--name-only', second, third).split(), ['CHANGELOG.md', 'a.txt'])
        self.assertNotIn('changelog.d', self.git('ls-tree', '-r', '--name-only', third))
        self.assertIn('- A.\n\n- B.\n\n- Old.\n', (self.repo / 'CHANGELOG.md').read_text())
        self.assertEqual({self.queue.status(task_id)['status'] for task_id in ids}, {'published'})

    def test_a_stack_is_judged_by_the_paths_of_all_its_commits(self):
        self.commit('Docs', {'a.txt': 'one\n'})
        self.commit('Toolchain', {'Package.swift': '// new\n'})
        response = self.submit_commits(self.base + '..HEAD', checks=('--full-native-tests',))
        self.assertTrue(response['app_code'] and response['needs_live'])
        self.assertEqual([check['kind'] for check in response['checks']], ['build', 'native-tests'])
        for task in response['tasks']:
            spec = self.queue.status(task['id'])['spec']
            self.assertEqual((spec['scope_reason'], spec['needs_live']), ('build/toolchain change: Package.swift', True))

    def test_a_partly_submitted_stack_is_cancelled_and_can_be_retried(self):
        self.stack_worktree()
        submit, calls = module.submit_task_object, []

        def fail_second(*args, **kwargs):
            calls.append(args)
            if len(calls) == 2:
                raise OSError('disk')
            return submit(*args, **kwargs)
        with patch.object(module, 'submit_task_object', side_effect=fail_second), self.assertRaisesRegex(OSError, 'disk'):
            self.submit_commits('main..stack')
        self.assertEqual([task['status'] for task in self.queue.status()], ['cancelled'])
        retried = self.submit_commits('main..stack')
        self.assertTrue(all('-r2-' in task['id'] and task['status'] == 'queued' for task in retried['tasks']))

    def test_unusable_commit_stacks_are_refused(self):
        def merge():
            self.git('checkout', '-q', '-b', 'side')
            self.commit('Side', {'side.txt': 'x\n'})
            self.git('checkout', '-q', 'case')
            self.commit('Main', {'a.txt': 'x\n'})
            self.git('merge', '-q', '--no-edit', 'side')

        def submodule():
            self.git('update-index', '--add', '--cacheinfo', '160000,' + self.base + ',sub')
            self.git('commit', '-qm', 'Sub')
        one = lambda message: lambda: self.commit(message, {'a.txt': 'x\n'})
        path = lambda name, content='x\n': lambda: self.commit('Change', {name: content})
        cases = {
            'merge': (merge, 'is a merge'), 'empty': (lambda: self.git('commit', '-q', '--allow-empty', '-m', 'Empty'), 'is empty'),
            'message': (one(''), 'has no message'), 'attribution': (one('Change\n\nCo-Authored-By: Bot <b@example.test>'), 'attribution'),
            'docs': (path('docs/a.md'), 'forbidden path'), 'build': (path('build/a'), 'build'), 'env': (path('Web/.env.local'), 'secret env'),
            'symlink': (path('link', Path('a.txt')), 'symlinks'), 'submodule': (submodule, 'submodules'),
            'fragment': (path('changelog.d/ab.md', 'Text\n'), 'bullet'), 'ignored': (path('sub/.build/x'), 'gitignored'),
        }
        for name, (make, pattern) in cases.items():
            with self.subTest(name=name):
                self.git('checkout', '-q', '-B', 'case', self.base)
                make()
                with self.assertRaisesRegex(ValueError, pattern):
                    self.submit_commits(self.base + '..HEAD')
        self.git('checkout', '-q', '-B', 'case', self.base)
        self.commit('Good', {'a.txt': 'x\n', '.env.example': 'A=\n'})
        self.git('branch', '-f', 'other', self.base)
        self.git('checkout', '-q', 'other')
        self.commit('Other', {'a.txt': 'y\n'})
        for commit_range, pattern in {'case': 'must be', 'main...case': 'must be', '..case': 'must be', 'main..': 'must be', '--all..case': 'must be',
                                      'main..main': 'no commits', 'other..case': 'not an ancestor', 'case..main': 'not an ancestor'}.items():
            with self.subTest(range=commit_range), self.assertRaisesRegex(ValueError, pattern):
                self.submit_commits(commit_range)
        with self.assertRaisesRegex(ValueError, 'at least one check'):
            self.submit_commits('main..case', checks=())
        (self.repo / 'a.txt').write_text('dirty\n')
        with self.assertRaisesRegex(ValueError, 'uncommitted changes'):
            self.submit_commits('main..case')
        self.assertEqual(self.queue.status(), [])
        response = self.submit_commits('main..case', '--allow-dirty')
        self.assertEqual((len(response['tasks']), response['omitted_dirty_files']), (1, ['a.txt']))

    def test_bad_fragments_are_refused_by_both_commands(self):
        for name, files in {'mixed': {'CHANGELOG.md': '## [Unreleased]\n\n- X.\n', 'changelog.d/ab.md': '- A.\n'}, 'header': {'changelog.d/ab.md': '## [2.0.0]\n'},
                            'large': {'changelog.d/ab.md': '- ' + 'x' * 2047}, 'empty': {'changelog.d/ab.md': '\n'}, 'lines': {'changelog.d/ab.md': '- x\n' * 6},
                            'prose': {'changelog.d/ab.md': 'Text\n'}, 'folder': {'changelog.d/sub/ab.md': '- A.\n'}, 'slug': {'changelog.d/AB.md': '- A.\n'}}.items():
            with self.subTest(name=name):
                self.write(files)
                with self.assertRaises(ValueError):
                    self.submit_files(*files)
                with self.assertRaises(ValueError):
                    self.submit(name, files)
        (self.repo / 'changelog.d').mkdir(exist_ok=True)
        os.symlink('../a.txt', self.repo / 'changelog.d/ab.md')
        with self.assertRaisesRegex(ValueError, 'symlink'):
            self.submit_files('changelog.d/ab.md')
        link = Path(self.temp.name) / 'link.patch'
        link.write_bytes(module.generate_files_patch(self.repo, self.base, ['changelog.d/ab.md']))
        with self.assertRaisesRegex(ValueError, 'symlink'):
            module.submit_task_object(self.queue, self.repo, self.state, dict(id='link', base=self.base, patch=str(link), checks=[dict(kind='verification-tests')]))
        self.assertEqual(self.queue.db.execute('SELECT count(*) FROM tasks').fetchone()[0], 0)

    def test_warm_pool_slot_refuses_submit_and_install_without_solo(self):
        slot = Path(self.temp.name) / 'slot-0'
        self.git('worktree', 'add', '-q', '-b', 'plan-branch', str(slot), self.base)
        self.commit('Step 1', {'a.txt': 'from-slot\n'}, slot)
        self.assertEqual(module.pool_slot_worktree_root(slot), slot.resolve())
        sub = slot / 'nested'
        sub.mkdir()
        self.assertEqual(module.pool_slot_worktree_root(sub), slot.resolve())
        self.assertIsNone(module.pool_slot_worktree_root(self.repo))

        with self.assertRaisesRegex(ValueError, r'submit-commits refused.*park_branch.*--pool-no-restart|submit-commits refused.*--pool-no-restart.*park_branch'):
            self.submit_commits(self.base + '..HEAD', '--worktree', str(slot))
        solo_commits = self.submit_commits(self.base + '..HEAD', '--worktree', str(slot), '--solo')
        self.assertEqual(len(solo_commits['tasks']), 1)

        (slot / 'a.txt').write_text('dirty-slot\n')
        with self.assertRaisesRegex(ValueError, r'submit-files refused.*--pool-no-restart.*park_branch'):
            self.submit_files('a.txt', '--worktree', str(slot))
        solo_files = self.submit_files('a.txt', '--worktree', str(slot), '--solo')
        self.assertEqual(self.queue.status(solo_files)['status'], 'queued')

        old_cwd = Path.cwd()
        try:
            os.chdir(slot)
            with self.assertRaisesRegex(ValueError, r'install refused.*--pool-no-restart.*park_branch'):
                module.install_batch(self.queue, self.repo, self.state, 'missing-batch')
            with self.assertRaisesRegex(ValueError, 'unknown batch'):
                module.install_batch(self.queue, self.repo, self.state, 'missing-batch', allow_pool_slot=True)
        finally:
            os.chdir(old_cwd)


def web_package(version='1.0.0', **extra):
    return dict(version=version, integrity='sha512-' + version, resolved='https://registry.test/' + version, **extra)


def web_lock(**packages):
    return {'packages': {'node_modules/' + name.replace('_', '-'): value for name, value in packages.items()}}


class WebLockfileTests(unittest.TestCase):
    def matches(self, batch, installed):
        return module.web_lockfile_matches_installed(batch, installed, 'darwin', 'arm64')

    def test_installed_packages_must_be_identical_and_known(self):
        batch = web_lock(a=web_package())
        self.assertTrue(self.matches({'packages': {'': {'name': 'web'}, **batch['packages']}}, web_lock(a=web_package())))
        self.assertFalse(self.matches(batch, web_lock(a=web_package(), extra=web_package())))
        for field in ('version', 'integrity', 'resolved'):
            with self.subTest(field=field):
                self.assertFalse(self.matches(batch, web_lock(a=dict(web_package(), **{field: 'other'}))))

    def test_only_optional_packages_of_another_platform_may_be_missing(self):
        for expected, extra in (
            (False, {}),
            (False, {'optional': True}),
            (False, {'os': ['linux']}),
            (False, {'optional': True, 'os': ['darwin'], 'cpu': ['arm64']}),
            (False, {'optional': True, 'os': ['!win32']}),
            (True, {'optional': True, 'os': ['linux'], 'cpu': ['arm64']}),
            (True, {'optional': True, 'os': ['darwin'], 'cpu': ['x64']}),
            (True, {'optional': True, 'os': ['!darwin']}),
            (True, {'optional': True, 'cpu': ['!arm64']}),
        ):
            with self.subTest(extra=extra):
                self.assertEqual(self.matches(web_lock(a=web_package(), native=web_package(**extra)), web_lock(a=web_package())), expected)

    def test_host_platform_uses_npm_names(self):
        for machine, cpu in (('arm64', 'arm64'), ('x86_64', 'x64'), ('aarch64', 'arm64')):
            with patch.object(module.platform, 'machine', return_value=machine):
                self.assertEqual(module._host_npm_platform(), (sys.platform, cpu))


class WebNodeModulesTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.repo, self.worktree, self.state = self.root / 'repo', self.root / 'wt', self.root / 'state'
        self.checkout = self.state / 'worktree'
        self.lock = web_lock(a=web_package())
        (self.checkout / 'Web').mkdir(parents=True)
        (self.checkout / 'Web/package-lock.json').write_text(json.dumps(self.lock))
        self.target = self.checkout / 'Web/node_modules'
        self.staging = self.state / 'staging'
        self.stamp = self.state / 'web-node-modules-stamp.json'

    def install(self, root, lock=None, marker='source'):
        node_modules = root / 'Web/node_modules'
        (node_modules / 'a').mkdir(parents=True, exist_ok=True)
        (node_modules / 'a/index.js').write_text(marker)
        (node_modules / '.package-lock.json').write_text(json.dumps(lock or self.lock))
        return node_modules

    def sync(self):
        return module.sync_web_node_modules(self.checkout, self.state, self.worktree, self.repo)

    def old_target(self):
        self.target.mkdir()
        (self.target / 'old').write_text('old')

    def assert_old_target_kept(self):
        self.assertEqual((self.target / 'old').read_text(), 'old')
        self.assertEqual(list(self.staging.iterdir()), [])
        self.assertFalse(self.stamp.exists())

    def test_source_prefers_the_worktree_and_skips_symlinks_and_mismatches(self):
        in_repo = self.install(self.repo)
        in_worktree = self.install(self.worktree)
        resolve = lambda: module.resolve_web_source(self.worktree, self.repo, self.lock)
        self.assertEqual(resolve(), in_worktree)
        self.install(self.worktree, web_lock(a=web_package('2.0.0')))
        self.assertEqual(resolve(), in_repo)
        in_repo.rename(self.root / 'moved')
        in_repo.symlink_to(self.root / 'moved')
        with self.assertRaises(ValueError) as refused:
            resolve()
        self.assertIn(f"Run 'cd {self.worktree}/Web && npm ci', then resubmit", str(refused.exception))
        self.assertIn('never drop or bypass', str(refused.exception))

    def test_sync_replaces_the_install_purges_caches_and_uses_the_stamp(self):
        source = self.install(self.worktree)
        for cache in ('.vite', '.cache'):
            (source / cache).mkdir()
        self.old_target()
        self.assertEqual(self.sync(), source)
        self.assertEqual((self.target / 'a/index.js').read_text(), 'source')
        self.assertFalse(any((self.target / name).exists() for name in ('old', '.vite', '.cache')))
        self.assertTrue((source / '.vite').exists())
        self.assertEqual(list(self.staging.iterdir()), [])
        with patch.object(module.subprocess, 'run', side_effect=AssertionError('copied again')):
            self.sync()
        os.utime(source / '.package-lock.json', ns=(1, 1))
        (source / 'a/index.js').write_text('reinstalled')
        self.sync()
        self.assertEqual((self.target / 'a/index.js').read_text(), 'reinstalled')

    def test_a_stamp_without_a_valid_install_is_not_trusted(self):
        self.install(self.worktree)
        self.sync()
        module.shutil.rmtree(self.target)
        self.sync()
        self.assertTrue((self.target / 'a/index.js').exists())

    def test_failed_clone_falls_back_to_a_clean_plain_copy(self):
        self.install(self.worktree)
        real_run, calls = subprocess.run, []
        def run(argv, **kwargs):
            calls.append(argv[1])
            if argv[1] == '-cR':
                Path(argv[-1]).mkdir()
                (Path(argv[-1]) / 'partial').write_text('partial')
                return subprocess.CompletedProcess(argv, 1, b'', b'cross-device')
            return real_run(argv, **kwargs)
        with patch.object(module.subprocess, 'run', side_effect=run):
            self.sync()
        self.assertEqual(calls, ['-cR', '-R'])
        self.assertTrue((self.target / 'a/index.js').exists())
        self.assertFalse((self.target / 'partial').exists())

    def test_failed_copy_keeps_the_previous_install(self):
        self.install(self.worktree)
        self.old_target()
        with patch.object(module.subprocess, 'run', side_effect=lambda argv, **kw: subprocess.CompletedProcess(argv, 1, b'', b'disk full')):
            with self.assertRaisesRegex(ValueError, 'disk full'):
                self.sync()
        self.assert_old_target_kept()

    def test_source_changed_during_the_copy_keeps_the_previous_install(self):
        source = self.install(self.worktree)
        self.old_target()
        real_run = subprocess.run
        def touch():
            os.utime(source / '.package-lock.json', ns=(1, 1))
        def remove():
            (source / '.package-lock.json').unlink()
        for change in (touch, remove):
            def run(argv, **kwargs):
                result = real_run(argv, **kwargs)
                change()
                return result
            with self.subTest(change=change.__name__), patch.object(module.subprocess, 'run', side_effect=run):
                with self.assertRaisesRegex(ValueError, 'changed during the copy'):
                    self.sync()
                self.assert_old_target_kept()

    def test_failed_swap_rolls_back(self):
        self.install(self.worktree)
        self.old_target()
        real_rename = os.rename
        def rename(source, destination):
            if Path(source).name.startswith('web-nm-'):
                raise OSError('rename failed')
            real_rename(source, destination)
        with patch.object(module.os, 'rename', side_effect=rename), self.assertRaisesRegex(OSError, 'rename failed'):
            self.sync()
        self.assert_old_target_kept()

    def test_staging_cleanup_skips_live_processes(self):
        self.staging.mkdir()
        own = os.getpid()
        for name in (f'web-nm-{own}', 'web-nm-1001', 'old-1001', 'web-nm-1002', 'old-1003', 'unrelated'):
            (self.staging / name).mkdir()
        def kill(pid, signal):
            self.assertEqual(signal, 0)
            if pid == 1001:
                raise ProcessLookupError
            if pid == 1002:
                raise PermissionError
        with patch.object(module.os, 'kill', side_effect=kill):
            module._clean_web_staging(self.staging)
        self.assertEqual(sorted(p.name for p in self.staging.iterdir()), ['old-1003', 'unrelated', 'web-nm-1002'])

    def test_batch_preparation_tries_every_submitting_worktree(self):
        self.install(self.worktree)
        missing = str(self.root / 'removed')
        module.prepare_web({'web_source_roots': [missing, str(self.worktree)]}, self.checkout, self.state, self.repo)
        self.assertTrue(self.target.is_dir())
        with self.assertRaisesRegex(ValueError, 'npm ci'):
            module.prepare_web({'web_source_roots': [missing]}, self.checkout, self.state, self.repo)


class SubmitGuardrailTests(unittest.TestCase):
    """Real Git fixture; the toolchain fingerprint and the checks themselves are fakes."""

    def setUp(self):
        import verification_queue
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name).resolve() / 'repo'
        self.repo.mkdir()
        self.state = self.repo / '.build/verification'
        self.lock = web_lock(a=web_package())
        for name, text in {'a': 'base\n', 'Package.swift': '// base\n', '.gitignore': '.build/\nnode_modules\n',
                           'Web/package-lock.json': json.dumps(self.lock)}.items():
            (self.repo / name).parent.mkdir(exist_ok=True)
            (self.repo / name).write_text(text)
        self.git('init', '-q')
        self.git('add', '.')
        self.git('-c', 'user.name=T', '-c', 'user.email=t@example.test', 'commit', '-qm', 'base')
        self.base = self.git('rev-parse', 'HEAD').strip()
        (self.repo / 'a').write_text('changed\n')
        self.queue = verification_queue.VerificationQueue(self.state)
        self.addCleanup(self.queue.close)
        identity = {'environment': {}, 'tools': {}, 'inputs': {}}
        for name, value in (('fingerprint', identity), ('capture', None)):
            target = (module, 'fingerprint') if name == 'fingerprint' else (verification_queue, 'capture_requester')
            patcher = patch.object(*target, return_value=value)
            setattr(self, name, patcher.start())
            self.addCleanup(patcher.stop)

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], text=True)

    def main(self, *args):
        output = io.StringIO()
        argv = ['verify-project.py', '--repo', str(self.repo), '--state-dir', str(self.state), *args]
        with patch.object(sys, 'argv', argv), contextlib.redirect_stdout(output):
            module.main()
        return json.loads(output.getvalue())

    def submit(self, *args, files=('a',)):
        return self.main('submit-files', '--title', 'Guard', *args, '--files', *files)

    def refused(self, pattern, *args, **kwargs):
        with patch.object(module, 'generate_files_patch', side_effect=AssertionError('not fail-fast')):
            with self.assertRaisesRegex(ValueError, pattern):
                self.submit(*args, **kwargs)
        self.fingerprint.assert_not_called()

    def install_web(self, root, lock=None):
        (root / 'Web/node_modules').mkdir(parents=True)
        (root / 'Web/node_modules/.package-lock.json').write_text(json.dumps(lock or self.lock))

    def test_full_native_is_refused_before_any_work(self):
        for flags in ((), ('--allow-full-native-tests',), ('--allow-full-native-tests', '--scope-reason', ' '), ('--scope-reason', 'broad')):
            with self.subTest(flags=flags):
                self.refused('full native suite is refused', '--full-native-tests', *flags)

    def test_full_native_opt_in_and_toolchain_reason_are_recorded(self):
        spec = self.submit('--full-native-tests', '--allow-full-native-tests', '--scope-reason', 'cross-module')['spec']
        self.assertEqual((spec['allow_full_native_tests'], spec['scope_reason']), (True, 'cross-module'))
        (self.repo / 'Package.swift').write_text('// changed\n')
        spec = self.submit('--full-native-tests', '--no-live', files=('Package.swift',))['spec']
        self.assertEqual(spec['scope_reason'], 'build/toolchain change: Package.swift')
        self.assertNotIn('allow_full_native_tests', spec)

    def test_an_unchanged_toolchain_file_does_not_justify_the_full_suite(self):
        with self.assertRaisesRegex(ValueError, 'full native suite is refused'):
            self.submit('--full-native-tests', '--no-live', files=('a', 'Package.swift'))
        self.fingerprint.assert_not_called()

    def test_manifests_follow_the_same_full_native_policy(self):
        patch_file = self.repo.parent / 'task.patch'
        patch_file.write_text(self.git('diff', '--', 'a'))
        manifest = self.repo.parent / 'task.json'
        task = {'id': 'm', 'base': self.base, 'patch': 'task.patch', 'checks': [{'kind': 'native-tests', 'filters': []}]}
        for extra in ({}, {'scope_reason': 'broad'}, {'allow_full_native_tests': True}):
            manifest.write_text(json.dumps({**task, **extra}))
            with self.subTest(extra=extra), self.assertRaisesRegex(ValueError, 'full native suite is refused'):
                self.main('submit', str(manifest))
        manifest.write_text(json.dumps({**task, 'allow_full_native_tests': 'yes', 'scope_reason': 'broad'}))
        with self.assertRaisesRegex(ValueError, 'must be a boolean'):
            self.main('submit', str(manifest))
        self.fingerprint.assert_not_called()
        manifest.write_text(json.dumps({**task, 'allow_full_native_tests': True, 'scope_reason': 'broad'}))
        self.assertTrue(self.main('submit', str(manifest))['spec']['allow_full_native_tests'])

    def test_failure_cap_refuses_before_the_fingerprint(self):
        for number in range(2):
            (self.repo / 'a').write_text(f'attempt {number}\n')
            self.submit('--verification-tests')
            self.assertEqual(self.queue.execute_next(lambda *args: 1)['status'], 'failed')
        self.fingerprint.reset_mock()
        for flags in ((), ('--override-failure-cap',), ('--scope-reason', 'fixed')):
            with self.subTest(flags=flags), self.assertRaisesRegex(ValueError, '2 consecutive'):
                self.submit('--verification-tests', *flags)
        self.fingerprint.assert_not_called()
        override = ('--verification-tests', '--override-failure-cap', '--scope-reason', 'fixed')
        accepted = self.submit(*override)
        self.assertTrue(accepted['spec']['override_failure_cap'])
        self.assertTrue(self.submit(*override)['deduplicated'])

    def test_web_mismatch_is_refused_before_any_work_and_only_for_web_checks(self):
        self.refused('npm ci', '--web-build')
        self.refused('npm ci', '--web-tests', 'src/a.test.ts')
        self.submit('--verification-tests')

    def test_web_uses_the_submitted_lockfile_only_when_it_is_in_files(self):
        self.install_web(self.repo)
        (self.repo / 'Web/package-lock.json').write_text(json.dumps(web_lock(a=web_package('2.0.0'))))
        self.assertNotIn('web_source_root', self.submit('--web-build')['spec'])
        self.fingerprint.reset_mock()
        self.refused('npm ci', '--web-build', files=('Web/package-lock.json',))

    def test_web_batch_copies_from_the_worktree_and_records_the_sidecar(self):
        worktree = self.repo.parent / 'wt'
        self.git('worktree', 'add', '-q', '--detach', str(worktree), self.base)
        (worktree / 'a').write_text('from worktree\n')
        self.install_web(worktree)
        submitted = self.submit('--web-build', '--scope-reason', 'web only', '--worktree', str(worktree))
        self.assertEqual(submitted['spec']['web_source_root'], str(worktree))
        installed = self.state / 'worktree/Web/node_modules'
        def check(argv, **kwargs):
            self.assertEqual(argv, ['npm', 'run', 'build'])
            self.assertFalse((installed / '.vite').exists())
            return subprocess.CompletedProcess(argv, 0)
        real_sync = module.sync_web_node_modules
        def sync(*args, **kwargs):
            real_sync(*args, **kwargs)
            (installed / '.vite').mkdir()
        runner = module.make_runner(self.repo, self.state, self.queue)
        with patch.object(module, 'preflight'), patch.object(module, 'run_check', side_effect=check), \
             patch.object(module, 'sync_web_node_modules', side_effect=sync):
            batch = self.queue.execute_next(runner, resolve_identity=runner.resolve_identity)
        self.assertEqual(batch['status'], 'verified')
        self.assertTrue((installed / '.package-lock.json').is_file())
        sidecar = json.loads(next((self.state / 'logs').glob(batch['id'] + '-*.json')).read_text())
        self.assertEqual((sidecar['scope_reason'], sidecar['allow_full_native_tests']), ('web only', False))

    def test_web_mismatch_at_batch_start_stops_before_the_build(self):
        self.install_web(self.repo)
        self.submit('--build', '--web-build')
        module.shutil.rmtree(self.repo / 'Web/node_modules')
        runner = module.make_runner(self.repo, self.state, self.queue)
        with patch.object(module, 'preflight'), patch.object(module, 'run_check', side_effect=AssertionError('check launched')):
            with self.assertRaisesRegex(ValueError, 'npm ci'):
                self.queue.execute_next(runner, resolve_identity=runner.resolve_identity)
        self.assertEqual(self.queue.consecutive_failures(None, self.base), 0)

    def test_native_tests_skip_the_python_checks_only_for_unrelated_paths(self):
        (self.repo / 'scripts').mkdir()
        (self.repo / 'scripts/x.py').write_text('new\n')
        check = {'kind': 'native-tests', 'filters': ['One']}
        for path, probe, skipped in (('a', False, '1'), ('scripts/x.py', False, None), ('a', True, None)):
            with self.subTest(path=path, probe=probe):
                spec = self.submit('--native-tests', 'One', '--no-live', files=(path,))['spec']
                batch = {'id': f'batch-{probe}-{Path(path).stem}', 'base': self.base, 'tasks': [spec], 'checks': [check], 'restrictions': {}}
                checkout = self.state / 'bisect-worktrees/bisect-1' if probe else None
                runner = module.make_runner(self.repo, self.state, checkout=checkout, probe=probe)
                with patch.object(module, 'preflight'), patch.dict(os.environ, {'SWITCHBOARD_SKIP_PYTHON_CHECKS': '1'}), \
                     patch.object(module, 'run_check', return_value=subprocess.CompletedProcess([], 0)) as run:
                    self.assertEqual(runner(batch, check, self.state / 'logs/x.log'), 0)
                self.assertEqual(run.call_args.kwargs['env'].get('SWITCHBOARD_SKIP_PYTHON_CHECKS'), skipped)
                self.assertIn('PATH', run.call_args.kwargs['env'])

    def test_every_source_that_the_python_checks_read_makes_them_run(self):
        root = module.ROOT
        checks = runpy.run_path(str(root / 'scripts/run-python-checks.py'))['CHECKS']
        read = set()
        for script in (*checks, 'scripts/compat-check.py', '.agents/skills/access-review/scripts/access_requests.py'):
            read.update(re.findall(r"""/ ["'](Sources/[^"'{]+)["']""", (root / script).read_text()))
        read = {path for path in read if (root / path).is_file()}
        self.assertGreater(len(read), 5)
        for path in (*read, 'scripts/x.py', 'MailRuntime/server.py', 'CHANGELOG.md', 'changelog.d/x.md', 'app-identity.json', 'Package.resolved',
                     '.agents/skills/x', 'Skills/x/y.py', 'Tests/Fixtures/saved-state.json'):
            self.assertTrue(module.affects_python_checks(path), path)
        for path in ('Sources/AppUI/ChatView.swift', 'Web/src/a.ts', 'Tests/AppUITests/a.swift', 'README.md'):
            self.assertFalse(module.affects_python_checks(path), path)

    def test_a_build_that_found_no_free_slot_is_tried_again(self):
        self.submit('--build')
        codes = [75, 1]
        def check(argv, stdout, **kwargs):
            stdout.write('Waiting: x\nNot started: waited 600 s: heavy_slots_full\n')
            return subprocess.CompletedProcess(argv, codes.pop(0))
        with patch.object(module, 'preflight') as preflight, patch.object(module, 'run_check', side_effect=check):
            for status, detail in [('planned', 'heavy_slots_full; no check launched'), ('failed', 'build returned 1')]:
                runner = module.make_runner(self.repo, self.state, self.queue)
                batch = self.queue.execute_next(runner, resolve_identity=runner.resolve_identity)
                self.assertEqual(batch['status'], status)
                self.assertIn(detail, batch['detail'])
        self.assertEqual({call.kwargs['weight'] for call in preflight.call_args_list}, {module.host_resources.load_config()['fullAppBuildSlotWeight']})

    def test_commit_message_makes_a_live_task_ride_a_train(self):
        for path in ('Sources/ModA/x.swift', 'Tests/ModATests/x.swift', 'guides/x.md'):
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text('new\n')
        files = ('a', 'Sources/ModA/x.swift', 'Tests/ModATests/x.swift', 'guides/x.md')
        train = self.submit('--build', '--commit-message', ' Ship it ', files=files)
        self.assertEqual((train['spec']['needs_live'], train['train_eligible'], train['commit_message']), (True, True, 'Ship it'))
        self.assertEqual(train['touched_targets'], ['ModA', 'ModATests', 'a', 'guides'])
        for flags in (('--needs-live', '--solo'), ('--no-live',)):
            with self.subTest(flags=flags):
                task = self.submit('--verification-tests', '--commit-message', 'Ship it', *flags)
                self.assertEqual((task['train_eligible'], task['commit_message']), (False, 'Ship it'))
        self.assertFalse(self.submit('--verification-tests', '--needs-live')['train_eligible'])

    def test_bad_commit_messages_are_refused(self):
        self.refused('--commit-message must be non-empty', '--verification-tests', '--needs-live', '--commit-message', '   ')
        with self.assertRaisesRegex(ValueError, 'attribution'):
            self.submit('--verification-tests', '--needs-live', '--commit-message', 'Ship\n\nCo-Authored-By: Bot <b@example.test>')
        self.assertEqual(self.queue.status(), [])


class TrainFailureTextTests(unittest.TestCase):
    def test_classify_failure(self):
        compile_error = '/r/Sources/A/a.swift:1:2: error: no such module'
        no_space = 'No space left on device'
        for expected, kind, code, text in (
            ('infra', 'build', 75, ''), ('infra', 'build', 137, ''), ('infra', 'native-tests', -9, ''),
            ('infra', 'build', 1, 'write: ENOSPC'), ('infra', 'native-tests', 1, no_space), ('infra', 'build', 1, 'zsh: Killed: 9'),
            ('infra', 'verification-tests', 1, 'MemoryError'), ('infra', 'native-tests', 1, 'syspolicyd crashed'),
            ('timeout', 'build', 124, ''), ('timeout', 'native-tests', 124, no_space),
            ('compile', 'build', 1, 'failed'), ('compile', 'native-tests', 1, compile_error), ('compile', 'web-tests', 1, 'error TS2322: bad'),
            ('test', 'native-tests', 1, 'Test x failed'), ('test', 'web-tests', 1, 'FAIL src/a.test.ts'),
            # A test may print the words of a host failure long before the end of the log.
            ('test', 'native-tests', 1, no_space + '\n' + 'x' * 5000), ('infra', 'native-tests', 1, 'x' * 5000 + no_space),
        ):
            with self.subTest(kind=kind, code=code, text=text[:40]):
                self.assertEqual(module.classify_failure(kind, code, text), expected)

    def test_classify_errors(self):
        for expected, error in (('infra', module.VerificationDeferred('host busy')), ('infra', MemoryError()),
                                ('infra', OSError(28, 'No space left on device')), ('infra', ValueError('syspolicyd crashed 3 times')),
                                (None, ValueError('other')), (None, OSError(2, 'No such file'))):
            with self.subTest(error=error):
                self.assertEqual(module.classify_failure('build', error=error), expected)

    def test_failing_targets(self):
        for line, expected in (
            ('/r/Sources/ModA/a.swift:1:1: error: bad', {'ModA'}),
            ('Tests/ModATests/x.swift:3: error: bad', {'ModATests', 'ModA'}),
            ('FAIL src/panel/a.test.ts', {'Web'}),
            ("error: link failed (in target 'ModB' from project 'P')", {'ModB'}),
            ('[3/9] Compiling Sources/ModC/c.swift', set()),
            ("note: built (in target 'ModC' from project 'P')", set()),
            ('error: something else', set()),
        ):
            with self.subTest(line=line):
                self.assertEqual(module.failing_targets(line), expected)
        self.assertEqual(module.failing_targets('Sources/A/a.swift: error: x\nSources/B/b.swift\nSources/C/c.swift: error: y'), {'A', 'C'})


class TrainCLITests(unittest.TestCase):
    """The train commands through `main`, with the fixture of the submit tests and no checks."""
    A, B, C = ({'claudeSession': name} for name in 'abc')
    setUp, git, main, submit = (getattr(SubmitGuardrailTests, name) for name in ('setUp', 'git', 'main', 'submit'))

    def cli(self, requester, *args):
        self.capture.return_value = requester
        return self.main(*args)

    def ready(self, passed=True):
        """A train of one task each of the chats A (leader) and B."""
        tasks = []
        for requester, name in ((self.A, 'a'), (self.B, 'b')):
            (self.repo / name).write_text('changed\n')
            self.capture.return_value = requester
            tasks.append(self.submit('--verification-tests', '--needs-live', '--commit-message', 'Ship ' + name, files=(name,))['id'])
        train_id = self.queue.open_train(self.A, None, self.base, tasks)['train']['id']
        if not passed:
            return train_id, None, tasks
        batch = self.queue.start_train_batch(train_id, self.base, tasks, {})['id']
        self.queue.pass_train_batch(train_id, batch, self.base)
        return train_id, batch, tasks

    def test_train_run_passes_its_options_and_exit_code(self):
        with patch.object(module, 'handle_train_run', side_effect=lambda *a, **k: (module.emit({}), (2, {}))[1]) as handler:
            with self.assertRaises(SystemExit) as stop:
                self.cli(self.A, 'train-run', '--train-id', 't', '--no-debounce', '--reclaim-reason', 'gone')
            self.assertEqual(stop.exception.code, 2)
            self.assertEqual(handler.call_args.args[3], self.A)
            self.assertEqual(handler.call_args.kwargs, {'train_id': 't', 'no_debounce': True, 'reclaim_reason': 'gone'})
            handler.side_effect = lambda *a, **k: (module.emit({}), (0, {}))[1]
            self.assertEqual(self.cli(self.A, 'train-run'), {})
            self.assertEqual(handler.call_args.kwargs, {'train_id': None, 'no_debounce': False, 'reclaim_reason': None})

    def test_run_delegates_only_the_train_tasks_of_the_caller(self):
        self.capture.return_value = self.A
        self.submit('--verification-tests', '--needs-live', '--commit-message', 'Ship a')
        with patch.object(module, 'handle_train_run', side_effect=lambda *a, **k: (module.emit({}), (2, {}))[1]) as handler:
            self.assertIsNone(self.cli(self.B, 'run'))
            handler.assert_not_called()
            with self.assertRaises(SystemExit) as stop:
                self.cli(self.A, 'run')
        self.assertEqual(stop.exception.code, 2)
        handler.assert_called_once()

    def test_train_run_applies_directives_before_anything_else(self):
        self.queue.acquire_slot(self.A, 'a')
        entry, _ = self.queue.enqueue_waitlist(self.B, 'b')
        code, payload = module.handle_train_run(self.queue, self.repo, self.state, self.A, {'_restart_pending': True, 'removedWaitlistIds': [entry['id']]},
                                                emit_output=False)
        self.assertEqual((code, payload['state'], self.queue.waitlist()), (2, 'deferred_restart_pending', []))

    def test_train_status_shows_the_summary_or_one_train(self):
        train_id, batch, tasks = self.ready()
        summary = self.cli(self.C, 'train-status')
        self.assertEqual(set(summary), {'active_train', 'train_runs', 'base_health'})
        self.assertEqual((summary['active_train']['id'], [t['id'] for t in summary['train_runs']]), (train_id, [train_id]))
        self.assertNotIn('split_state', summary['active_train'])
        one = self.cli(self.C, 'train-status', train_id)
        self.assertEqual((one['batch_id'], one['task_ids'], one['split_state']), (batch, tasks, {}))
        with self.assertRaisesRegex(ValueError, 'unknown train'):
            self.cli(self.C, 'train-status', 'missing')

    def test_reclaim_train_leader(self):
        train_id, _, _ = self.ready(passed=False)
        with self.assertRaisesRegex(module.SlotDisplaced, 'only a participant'):
            self.cli(self.C, 'reclaim-train-leader', train_id, '--reason', 'mine')
        train = self.cli(self.B, 'reclaim-train-leader', train_id, '--reason', 'leader gone')
        self.assertEqual((train['leader_requester'], train['leader_pid'], train['reclaim_reason']), (self.B, None, 'leader gone'))

    def test_mark_train_state(self):
        train_id, _, tasks = self.ready()
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.cli(self.A, 'mark-train-state', train_id, '--state', 'published')
        with self.assertRaisesRegex(module.SlotDisplaced, 'belongs to other chats'):
            self.cli(self.C, 'mark-train-state', train_id, '--state', 'cancelled')
        train = self.cli(self.B, 'mark-train-state', train_id, '--state', 'cancelled', '--detail', 'not needed')
        self.assertEqual((train['state'], train['detail']), ('cancelled', 'not needed'))
        self.assertEqual({self.queue.status(t)['status'] for t in tasks}, {'cancelled'})
        with self.assertRaisesRegex(ValueError, 'already cancelled'):
            self.cli(self.A, 'mark-train-state', train_id, '--state', 'failed')

    def evidence(self, batch):
        """An archived app of `batch` and the evidence that it runs."""
        import verification_snapshot
        directory = self.state / 'batches' / batch
        executable = directory / 'artifact' / module.BUNDLE_EXECUTABLE
        executable.parent.mkdir(parents=True)
        executable.write_text('app')
        (directory / 'snapshot').mkdir()
        (directory / 'snapshot/manifest.json').write_text(json.dumps({'digest': 'm', 'tree': 't'}))
        sha = module.digest(executable)
        (directory / 'artifact/identity.json').write_text(json.dumps(
            {'tree': 't', 'executable_sha256': sha, 'bundle_sha256': verification_snapshot.bundle_digest(executable.parents[2])}))
        path = self.repo.parent / 'evidence.json'
        path.write_text(json.dumps({'snapshot_digest': 'm', 'executable_sha256': sha, 'running_executable': str(executable), 'pid': 1,
                                    'verified_by': 'fixture', 'checks': ['ok']}))
        real_run = subprocess.run
        def run(argv, *args, **kwargs):
            return subprocess.CompletedProcess(argv, 0) if argv[0] == 'codesign' else real_run(argv, *args, **kwargs)
        for patcher in (patch.object(verification_snapshot, 'verify_build_info'), patch.object(module.subprocess, 'run', side_effect=run),
                        patch.object(module, 'process_identity', return_value=(str(executable), time.time() + 10))):
            self.enterContext(patcher)
        return str(path)

    def test_only_the_leader_confirms_for_all_participants(self):
        _, batch, tasks = self.ready()
        evidence = self.evidence(batch)
        with self.assertRaisesRegex(ValueError, 'only the train leader'):
            self.cli(self.B, 'confirm-live', batch, evidence, '--all-participants')
        self.assertEqual(self.cli(self.A, 'confirm-live', batch, evidence)['pending_participants'], [self.B])
        self.assertEqual({self.queue.status(t)['status'] for t in tasks}, {'awaiting_live'})
        self.cli(self.A, 'confirm-live', batch, evidence, '--all-participants')
        self.assertEqual({self.queue.status(t)['status'] for t in tasks}, {'verified'})

    def test_all_participants_needs_a_train(self):
        self.submit('--verification-tests', '--needs-live')
        batch = self.queue.execute_next(lambda *args: 0)
        with self.assertRaisesRegex(ValueError, 'only for a train batch'):
            self.cli(None, 'confirm-live', batch['id'], '--check', 'ok', '--all-participants')

    def test_publish_uses_the_stored_commit_messages(self):
        import verification_snapshot
        train_id, batch, tasks = self.ready()
        self.cli(self.A, 'confirm-live', batch, self.evidence(batch), '--all-participants')
        plan = {'commits': [{'id': t, 'commit': str(i) * 40} for i, t in enumerate(tasks)]}
        publish = lambda: self.cli(self.A, 'publish', batch, '--expected-remote-base', self.base)
        with patch.object(verification_snapshot, 'prepare_checkout'), patch.object(module, 'report_installed_app'), \
             patch.object(verification_snapshot, 'publication_plan', return_value=plan) as planned, \
             patch.object(verification_snapshot, 'publish_plan', return_value={'state': 'published', 'plan': plan}) as pushed:
            self.queue.db.execute('UPDATE tasks SET commit_message=NULL WHERE id=?', (tasks[1],))
            with self.assertRaisesRegex(ValueError, 'no stored commit message for ' + tasks[1]):
                publish()
            pushed.assert_not_called()
            self.queue.db.execute("UPDATE tasks SET commit_message='Ship b' WHERE id=?", (tasks[1],))
            self.assertEqual(publish()['state'], 'published')
        self.assertEqual(planned.call_args.args[2], dict(zip(tasks, ('Ship a', 'Ship b'))))
        self.assertEqual(self.queue.train(train_id)['state'], 'published')

    def test_a_train_without_a_verified_head_is_not_published(self):
        with self.assertRaisesRegex(ValueError, 'no verified HEAD'):
            module.require_train_head(self.queue, self.repo, {'id': 't', 'verified_head_sha': None}, self.base)


if __name__ == '__main__':
    unittest.main()
