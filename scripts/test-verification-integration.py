#!/usr/bin/env python3
"""Queue/snapshot/CLI acceptance tests. Git is real; builds and host probes are fake."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from verification_queue import REQUESTER_ENV, VerificationQueue

spec = importlib.util.spec_from_file_location('verify_project_integration', Path(__file__).with_name('verify-project.py'))
project = importlib.util.module_from_spec(spec)
spec.loader.exec_module(project)
REAL_RUN = subprocess.run
IDENTITY = {'tools': {'fixture': '1'}, 'inputs': {}, 'platform': 'fixture', 'environment': {}}


class VerificationIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='verification-integration-')
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / 'repo'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@localhost')
        self.git('remote', 'add', 'origin', '/nonexistent/fixture.git')
        (self.repo / '.gitignore').write_text('build/\n.build/\n')
        for name in ('a', 'b'):
            (self.repo / name).write_text('base\n')
        self.git('add', '.')
        self.git('commit', '-qm', 'base')
        self.base = self.git('rev-parse', 'HEAD').strip()
        self.state = self.repo / '.build/verification'
        self.queue = VerificationQueue(self.state)
        self.addCleanup(self.queue.close)
        # The chat that runs this suite must not become a requester of the fixture tasks.
        self.enterContext(patch.dict('os.environ'))
        for name, _ in REQUESTER_ENV:
            os.environ.pop(name, None)
        self.calls = []
        self.return_code = 0
        self.flaky = False
        self.zero_tests = False
        self.mutate_checkout = False
        self.enterContext(patch.object(project, 'fingerprint', return_value=IDENTITY))
        self.enterContext(patch.object(project, 'preflight'))
        self.enterContext(patch.object(project, 'run_check', side_effect=lambda argv, lease_fd=None, **kwargs: self.fake_run(argv, **kwargs)))
        self.enterContext(patch.object(project.subprocess, 'run', side_effect=self.fake_run))

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], stderr=subprocess.PIPE).decode()

    def fake_run(self, argv, **kwargs):
        if argv[:2] == ['zsh', 'scripts/build-app.sh']:
            self.calls.append(('build', Path(kwargs['cwd'])))
            executable = Path(kwargs['cwd']) / 'build/Switchboard.app/Contents/MacOS/Switchboard'
            executable.parent.mkdir(parents=True, exist_ok=True)
            executable.write_text('fixture executable')
            resources = executable.parents[1] / 'Resources'
            resources.mkdir(exist_ok=True)
            resources.joinpath('build-info.json').write_text(json.dumps({'commit': subprocess.check_output(['git', '-C', str(kwargs['cwd']), 'rev-parse', 'HEAD'], text=True).strip(), 'dirty': False}))
            if self.mutate_checkout:
                (Path(kwargs['cwd']) / 'a').write_text('unexpected mutation\n')
            return subprocess.CompletedProcess(argv, self.return_code)
        if argv[:2] == ['zsh', 'scripts/test.sh']:
            self.calls.append(('tests', Path(kwargs['cwd'])))
            if self.flaky:
                kwargs['stdout'].write('FLAKY (fixture retry)\n')
            if self.zero_tests:
                kwargs['stdout'].write('Test run with 0 tests passed\n')
            return subprocess.CompletedProcess(argv, self.return_code)
        if argv[0] == 'codesign':
            self.calls.append(('codesign', None))
            return subprocess.CompletedProcess(argv, 0)
        # Simulated remote: the sandbox refuses git's file transport.
        if argv[0] == 'git' and 'push' in argv:
            self.remote_main = argv[-1].split(':')[0]
            return subprocess.CompletedProcess(argv, 0, b'', b'')
        if argv[0] == 'git' and 'ls-remote' in argv:
            return subprocess.CompletedProcess(argv, 0, f'{self.remote_main}\t{argv[-1]}\n'.encode(), b'')
        if argv[0] not in ('git', 'cp'):
            self.fail('Unexpected subprocess in lightweight acceptance test: ' + repr(argv))
        return REAL_RUN(argv, **kwargs)

    def submit(self, name, file='a', before='base', after='changed', **extra):
        source = Path(self.temp.name) / (name + '.patch')
        source.write_text(f'diff --git a/{file} b/{file}\n--- a/{file}\n+++ b/{file}\n@@ -1 +1 @@\n-{before}\n+{after}\n')
        task = dict(id=name, base=self.base, patch=str(source), checks=[dict(kind='build')])
        task.update(extra)
        manifest = Path(self.temp.name) / (name + '.json')
        manifest.write_text(json.dumps(task))
        argv = ['verify-project.py', '--repo', str(self.repo), '--state-dir', str(self.state), 'submit', str(manifest)]
        with patch.object(sys, 'argv', argv), contextlib.redirect_stdout(io.StringIO()):
            project.main()
        return self.queue.status(name)

    def run_batch(self):
        runner = project.make_runner(self.repo, self.state, self.queue)
        return self.queue.execute_next(runner, resolve_identity=runner.resolve_identity)

    def reject_publish(self, batch):
        messages = Path(self.temp.name) / 'messages.json'
        messages.write_text('{}')
        with self.assertRaises(ValueError):
            project.publish_batch(self.queue, self.repo, self.state, batch['id'], messages, self.base, 'main')
        self.assertFalse((self.state / 'batches' / batch['id'] / 'publication-attempt.json').exists())

    def test_simultaneous_identical_patch_aliases_build_and_publish_once(self):
        self.submit('one')
        self.submit('alias')
        batch = self.run_batch()
        self.assertEqual([kind for kind, _ in self.calls], ['build'])
        self.assertEqual(batch['spec']['task_ids'], ['one', 'alias'])
        self.assertEqual(len(batch['spec']['tasks']), 1)
        self.assertEqual(self.queue.status('one')['status'], 'verified')
        self.assertEqual(self.queue.status('alias')['status'], 'verified')
        messages = Path(self.temp.name) / 'messages.json'
        messages.write_text(json.dumps({'one': 'Fix fixture', 'alias': 'Same requested fix'}))
        plans = []
        def published(repo, plan, attempt):
            plans.append(plan)
            return {'state': 'published'}
        with patch('verification_snapshot.publish_plan', side_effect=published):
            project.publish_batch(self.queue, self.repo, self.state, batch['id'], messages, self.base, 'main')
        self.assertEqual(len(plans[0]['commits']), 1)
        self.assertEqual(self.queue.status('one')['status'], 'published')
        self.assertEqual(self.queue.status('alias')['status'], 'published')

    def test_alias_dependency_edges_remain_topological(self):
        self.submit('one', after='first')
        self.submit('alias', after='first')
        self.submit('child', before='first', after='second', dependencies=['alias'])
        batch = self.run_batch()
        self.assertEqual([t['id'] for t in batch['spec']['tasks']], ['one', 'child'])
        self.assertEqual(batch['spec']['tasks'][1]['dependencies'], ['one'])
        self.assertEqual((self.state / 'worktree/a').read_text(), 'second\n')
        self.assertEqual(len(self.calls), 1)
        self.assertTrue(all(self.queue.status(t)['status'] == 'verified' for t in ('one', 'alias', 'child')))

    def test_zero_selected_native_tests_does_not_verify(self):
        self.submit('one', checks=[dict(kind='native-tests', filters=['MissingTests'])])
        self.zero_tests = True
        batch = self.run_batch()
        self.assertEqual(batch['status'], 'failed')
        self.reject_publish(batch)

    def test_two_submissions_combine_and_build_once(self):
        self.submit('one', file='a', after='first')
        self.submit('two', file='b', after='second')
        batch = self.run_batch()
        checkout = self.state / 'worktree'
        self.assertEqual((checkout / 'a').read_text(), 'first\n')
        self.assertEqual((checkout / 'b').read_text(), 'second\n')
        self.assertEqual([kind for kind, _ in self.calls], ['build'])
        self.assertEqual(batch['status'], 'verified')
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), self.base)
        self.assertEqual((self.repo / 'a').read_text(), 'base\n')

    def test_duplicate_resolved_tree_reuses_checks_and_artifact(self):
        self.submit('one')
        first = self.run_batch()
        self.submit('same-tree')
        second = self.run_batch()
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(second['status'], 'verified')
        artifact = self.state / 'batches' / second['id'] / 'artifact/Switchboard.app/Contents/MacOS/Switchboard'
        self.assertTrue(artifact.exists())
        self.assertNotEqual(first['id'], second['id'])

    def test_dependency_patch_changes_resolved_tree_and_reruns(self):
        self.submit('one', after='first')
        self.run_batch()
        self.submit('two', before='first', after='second', dependencies=['one'])
        batch = self.run_batch()
        self.assertEqual((self.state / 'worktree/a').read_text(), 'second\n')
        self.assertEqual(len(self.calls), 2)
        self.assertEqual(batch['status'], 'verified')

    def test_mutated_frozen_patch_is_rejected_without_build(self):
        task = self.submit('one')
        Path(task['spec']['patch']).write_text('tampered')
        with self.assertRaises(ValueError):
            self.run_batch()
        self.assertEqual(self.queue.status('one')['status'], 'interrupted')
        self.assertEqual(self.calls, [])

    def test_runner_mutation_is_rejected_after_check(self):
        self.submit('one')
        self.mutate_checkout = True
        with self.assertRaises(Exception):
            self.run_batch()
        self.assertEqual(self.queue.status('one')['status'], 'interrupted')
        self.assertFalse((self.state / 'batches' / self.queue.status('one')['batch_id'] / 'artifact').exists())

    def test_cancelled_patch_excluded_from_replanned_batch(self):
        self.submit('one', file='a')
        self.submit('two', file='b')
        self.queue.plan_batch()
        self.queue.cancel('one')
        batch = self.run_batch()
        self.assertEqual(batch['spec']['task_ids'], ['two'])
        self.assertEqual((self.state / 'worktree/a').read_text(), 'base\n')
        self.assertEqual((self.state / 'worktree/b').read_text(), 'changed\n')

    def test_failed_machine_check_blocks_publication(self):
        self.submit('one')
        self.return_code = 1
        batch = self.run_batch()
        self.assertEqual(batch['status'], 'failed')
        self.reject_publish(batch)

    def test_restriction_blocks_publication_after_success(self):
        self.submit('one', restrictions={'allow_publish': False})
        batch = self.run_batch()
        self.assertEqual(batch['status'], 'verified')
        self.reject_publish(batch)

    def test_live_required_remains_unpublished(self):
        self.submit('one', needs_live=True)
        batch = self.run_batch()
        self.assertEqual(batch['status'], 'awaiting_live')
        self.reject_publish(batch)

    # Install lease: one batch at a time owns build/Switchboard.app until live verification finishes.

    def built(self, name, file, **extra):
        self.submit(name, file=file, **{'after': name, 'title': 'Title of ' + name, **extra})
        batch = self.run_batch()
        self.assertIn(batch['status'], ('verified', 'awaiting_live'))
        return batch

    def install(self, batch, take_over=False, at=0, directives=None):
        home = Path(self.temp.name) / 'home'
        with patch.object(project.Path, 'home', return_value=home), \
             patch.object(project, 'request_restart', side_effect=lambda repo, path, allow_overwrite=False: self.restarts.append(batch['id']) or {'restart': 'requested'}), \
             contextlib.redirect_stderr(io.StringIO()) as stderr:
            result = project.install_batch(self.queue, self.repo, self.state, batch['id'], take_over=take_over,
                                           now=lambda: self.clock + at, directives=directives)
        return result, stderr.getvalue()

    def refused(self, batch, at=0, directives=None):
        before = self.installed_build_info()
        with self.assertRaises(project.InstallRefused) as caught:
            self.install(batch, at=at, directives=directives)
        # Nothing staged, replaced, recorded or requested.
        self.assertEqual(self.installed_build_info(), before)
        self.assertFalse((self.state / 'batches' / batch['id'] / 'install-attempt.json').exists())
        self.assertNotIn(batch['id'], self.restarts)
        self.assertEqual([p for p in (self.repo / 'build').iterdir() if p.name.startswith('verification-install-')], [])
        return caught.exception

    def installed_build_info(self):
        return (self.repo / 'build/Switchboard.app/Contents/Resources/build-info.json').read_text()

    def archived_build_info(self, batch):
        return (self.state / 'batches' / batch['id'] / 'artifact/Switchboard.app/Contents/Resources/build-info.json').read_text()

    def publish(self, batch):
        (self.state / 'batches' / batch['id'] / 'live-evidence.json').write_text('{}')
        messages = Path(self.temp.name) / 'messages.json'
        messages.write_text(json.dumps({t: 'Publish ' + t for t in batch['spec']['task_ids']}))
        with patch('verification_snapshot.publish_plan', return_value={'state': 'published'}):
            project.publish_batch(self.queue, self.repo, self.state, batch['id'], messages, self.base, 'main')

    def lease_fixture(self, **extra):
        self.restarts = []
        self.clock = 1_900_000_000.0
        first = self.built('first', 'a', needs_live=True, **extra)
        second = self.built('second', 'b', needs_live=True)
        self.install(first)
        self.assertEqual(self.installed_build_info(), self.archived_build_info(first))
        return first, second

    def test_live_confirmation_releases_before_publication(self):
        first, second = self.lease_fixture()
        refusal = self.refused(second, at=12 * 60)
        message = str(refusal)
        self.assertNotIn('\n', message)
        for expected in (first['id'], 'first (Title of first)', '12 min ago', 'live confirmation',
                         'confirm-live (success) or fail-live (observed failure)', f'install {second["id"]} --take-over', '15 min'):
            self.assertIn(expected, message)
        self.assertEqual(refusal.details['state'], 'refused')
        self.assertEqual(refusal.details['holder']['batch_id'], first['id'])
        # Exercise real evidence validation, mocking only process identity and signature checks.
        executable = self.repo / 'build/Switchboard.app/Contents/MacOS/Switchboard'
        manifest = json.loads((self.state / 'batches' / first['id'] / 'snapshot/manifest.json').read_text())
        evidence = Path(self.temp.name) / 'live.json'
        evidence.write_text(json.dumps(dict(snapshot_digest=manifest['digest'],
            executable_sha256=project.digest(executable), running_executable=str(executable),
            pid=123, verified_by='fixture', checks=['Observed expected behavior'])))
        with patch.object(project, 'process_identity', return_value=(str(executable), int(executable.stat().st_mtime) + 1)):
            project.confirm_live(self.queue, self.state, first['id'], evidence)
        self.assertFalse(self.queue.install_lease(self.clock)['active'])
        self.assertEqual(self.queue.status('first')['status'], 'verified')
        result, note = self.install(second, at=21 * 60)
        self.assertEqual(result['state'], 'waiting_for_restart')
        self.assertNotIn('displaced', result)
        self.assertEqual(note, '')
        self.assertEqual(self.installed_build_info(), self.archived_build_info(second))
        self.assertEqual(self.restarts, [first['id'], second['id']])
        self.assertEqual(self.queue.install_lease(self.clock)['batch_id'], second['id'])
        # Publication still works after another bundle has replaced the verified one.
        self.publish(first)
        self.assertEqual(self.queue.status('first')['status'], 'published')

    def assert_lease_ends(self, final):
        first, second = self.lease_fixture()
        self.refused(second)
        if final == 'blocked':
            self.queue.transition('first', 'blocked', 'fixture live check failed')
        else:
            # Not reachable after install through the CLI today; the lease must still not outlive it.
            self.queue.db.execute('UPDATE tasks SET status=? WHERE id=?', (final, 'first'))
        self.assertFalse(self.queue.install_lease(self.clock)['active'])
        result, _ = self.install(second)
        self.assertNotIn('displaced', result)
        self.assertEqual(self.installed_build_info(), self.archived_build_info(second))

    def test_lease_ends_when_holder_live_check_is_blocked(self):
        self.assert_lease_ends('blocked')

    def test_lease_ends_when_holder_failed(self):
        self.assert_lease_ends('failed')

    def test_lease_ends_when_holder_cancelled(self):
        self.assert_lease_ends('cancelled')

    def test_verified_install_never_holds_for_publication(self):
        self.restarts, self.clock = [], 1_900_000_000.0
        first = self.built('first', 'a', restrictions={'allow_publish': False})
        second = self.built('second', 'b')
        self.install(first)
        self.assertFalse(self.queue.install_lease(self.clock)['active'])
        self.install(second)
        self.assertFalse(self.queue.install_lease(self.clock)['active'])
        third = self.built('third', 'a', before='base', after='third')
        self.install(third)

    def test_fail_live_cli_releases_and_blocks_publication(self):
        first, second = self.lease_fixture()
        result = self.cli('fail-live', first['id'], '--reason', 'Observed broken behavior')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.queue.status('first')['status'], 'blocked')
        self.assertIn('Observed broken behavior', self.queue.status('first')['detail'])
        self.assertFalse(self.queue.install_lease(self.clock)['active'])
        self.reject_publish(first)
        self.install(second)

    def test_invalid_live_evidence_keeps_hold(self):
        first, second = self.lease_fixture()
        evidence = Path(self.temp.name) / 'invalid-live.json'
        evidence.write_text('{}')
        with self.assertRaises(ValueError):
            project.confirm_live(self.queue, self.state, first['id'], evidence)
        self.refused(second)
        for batch_id, reason in ((first['id'], '  '), ('missing', 'failure')):
            with self.assertRaises(ValueError):
                project.fail_live(self.queue, batch_id, reason)
        self.refused(second)

    def test_stale_lease_expires_after_the_limit(self):
        first, second = self.lease_fixture()
        self.refused(second, at=project.INSTALL_LEASE_LIMIT_SECONDS - 1)
        result, note = self.install(second, at=project.INSTALL_LEASE_LIMIT_SECONDS)
        self.assertEqual(result['displaced']['batch_id'], first['id'])
        self.assertEqual(result['displaced']['reason'], 'expired')
        self.assertIn('stale lease had expired', note)
        self.assertIn(first['id'], note)
        self.assertEqual(self.installed_build_info(), self.archived_build_info(second))
        lease = self.queue.install_lease(self.clock + project.INSTALL_LEASE_LIMIT_SECONDS)
        self.assertEqual((lease['batch_id'], lease['displaced']['reason']), (second['id'], 'expired'))
        attempt = json.loads((self.state / 'batches' / second['id'] / 'install-attempt.json').read_text())
        self.assertEqual(attempt['displaced']['batch_id'], first['id'])

    def test_take_over_is_explicit_and_records_the_displaced_holder(self):
        first, second = self.lease_fixture()
        self.refused(second, at=60)
        result, note = self.install(second, take_over=True, at=60)
        self.assertEqual((result['displaced']['batch_id'], result['displaced']['reason']), (first['id'], 'take_over'))
        self.assertEqual(result['displaced']['task_ids'], ['first'])
        self.assertIn('explicit --take-over', note)
        self.assertEqual(self.installed_build_info(), self.archived_build_info(second))
        self.assertEqual(self.queue.install_lease(self.clock)['displaced']['batch_id'], first['id'])
        # The displaced batch is now refused in turn; it does not get its bundle back automatically.
        with self.assertRaises(project.InstallRefused):
            self.install(first, at=120)
        self.assertEqual(self.installed_build_info(), self.archived_build_info(second))
        self.assertEqual(self.restarts, [first['id'], second['id']])

    def confirmed_first(self):
        """The first batch is installed and confirmed, so its lease no longer holds."""
        first, second = self.lease_fixture()
        self.queue.transition('first', 'verified', 'fixture live evidence')
        self.assertFalse(project.lease_view(self.queue, self.clock)['holds'])
        return first, second

    def directives(self, at=0, restart_pending=True):
        return {'_app_alive': True, '_restart_pending': restart_pending, 'observerAliveAt': self.clock + at}

    def assert_refusal(self, error, batch, holder):
        self.assertEqual((error.details['state'], error.details['batch_id'], error.details['holder']['batch_id']),
                         ('refused', batch['id'], holder['id']))
        self.assertEqual(error.details['reason'], str(error))
        self.assertEqual(len(str(error).splitlines()), 1)
        self.assertTrue(error.details['options'])

    def test_pending_restart_refuses_another_install_until_take_over(self):
        first, second = self.confirmed_first()
        self.assert_refusal(self.refused(second, at=60, directives=self.directives(at=50)), second, first)
        result, note = self.install(second, take_over=True, at=60, directives=self.directives(at=50))
        self.assertEqual(result['displaced'], {'batch_id': first['id'], 'installed_at': self.clock, 'age_seconds': 60.0,
                                               'task_ids': ['first'], 'reason': 'take_over', 'at': self.clock + 60})
        self.assertIn('explicit --take-over', note)
        self.assertEqual(self.queue.install_lease(self.clock)['displaced'], result['displaced'])

    def test_stale_or_absent_restart_request_does_not_block_install(self):
        _, second = self.confirmed_first()
        result, _ = self.install(second, at=600, directives=self.directives(at=0))
        self.assertNotIn('displaced', result)
        self.assertEqual(self.installed_build_info(), self.archived_build_info(second))

    def test_expired_lease_does_not_replace_a_build_that_waits_for_restart(self):
        first, second = self.lease_fixture()
        later = project.INSTALL_LEASE_LIMIT_SECONDS + 60
        self.assert_refusal(self.refused(second, at=later, directives=self.directives(at=later)), second, first)
        (self.repo / 'build/.pending/Switchboard.app').mkdir(parents=True)
        self.assert_refusal(self.refused(second, at=later), second, first)

    def test_staged_bundle_of_another_batch_refuses_install_until_take_over(self):
        first, second = self.confirmed_first()
        pending = self.repo / 'build/.pending/Switchboard.app'
        pending.parent.mkdir()
        for stage in (pending.mkdir, lambda: pending.symlink_to('missing')):
            stage()
            # The staged bundle counts even when the app's directives are old or absent.
            for directives in (None, self.directives(at=-600)):
                self.assert_refusal(self.refused(second, at=60, directives=directives), second, first)
            if not pending.is_symlink():
                pending.rmdir()
        with patch.object(project, 'bundle_running_and_supports_staged_swap', return_value=True):
            result, _ = self.install(second, take_over=True, at=60)
        self.assertEqual((result['displaced']['batch_id'], result['displaced']['reason']), (first['id'], 'take_over'))
        self.assertEqual((pending / 'Contents/Resources/build-info.json').read_text(), self.archived_build_info(second))

    def test_reinstalling_the_holder_keeps_the_attempt_guard(self):
        first, second = self.lease_fixture()
        self.assertEqual(self.install(first, at=60)[0]['state'], 'waiting_for_restart')
        self.assertEqual(self.restarts, [first['id'], first['id']])
        self.assertEqual(self.installed_build_info(), self.archived_build_info(first))
        lease = self.queue.install_lease(self.clock + 60)
        self.assertEqual((lease['batch_id'], lease['installed_at'], lease['displaced']), (first['id'], self.clock + 60, None))
        self.assert_reinstall_recorded(first)
        # The renewed lease still refuses another batch.
        self.refused(second, at=120)

    def assert_reinstall_recorded(self, batch):
        directory = self.state / 'batches' / batch['id']
        attempt = json.loads((directory / 'install-attempt.json').read_text())
        self.assertEqual((attempt['state'], attempt['attempts']), ('installed', 2))
        self.assertEqual(list(directory.glob('.install-attempt.json.*')), [])

    def cli(self, *args):
        return REAL_RUN([sys.executable, '-B', str(Path(project.__file__).resolve()), '--repo', str(self.repo),
                         '--state-dir', str(self.state), *args], capture_output=True, text=True)

    def test_cli_refusal_exit_and_status(self):
        self.restarts, self.clock = [], __import__('time').time() - 5 * 60
        first = self.built('first', 'a', needs_live=True)
        second = self.built('second', 'b', needs_live=True)
        status = json.loads(self.cli('status').stdout)
        self.assertIsNone(status['install_lease'])
        self.install(first)
        refused = self.cli('install', second['id'])
        self.assertEqual(refused.returncode, 1)
        self.assertEqual(len(refused.stderr.strip().splitlines()), 1)
        self.assertIn('install refused: batch ' + first['id'], refused.stderr)
        self.assertEqual(json.loads(refused.stdout)['holder']['batch_id'], first['id'])
        self.assertFalse((self.state / 'batches' / second['id'] / 'install-attempt.json').exists())
        status = json.loads(self.cli('status').stdout)
        lease = status['install_lease']
        self.assertEqual((lease['batch_id'], lease['holds'], lease['waiting_for']), (first['id'], True, 'live confirmation'))
        self.assertGreaterEqual(lease['age_seconds'], 5 * 60)
        self.assertLess(lease['expires_in_seconds'], project.INSTALL_LEASE_LIMIT_SECONDS - 5 * 60 + 1)
        self.assertNotIn('install_lease', json.loads((self.state / 'status.json').read_text()))
        self.queue.transition('first', 'verified', 'fixture live evidence')
        self.publish(first)
        lease = json.loads(self.cli('status').stdout)['install_lease']
        self.assertEqual((lease['batch_id'], lease['holds'], lease['waiting_for']), (first['id'], False, None))

    def test_flaky_exit_zero_does_not_verify(self):
        self.submit('one', checks=[dict(kind='native-tests', filters=['FixtureTests'])])
        self.flaky = True
        batch = self.run_batch()
        self.assertEqual([kind for kind, _ in self.calls], ['build', 'tests'])
        self.assertEqual(batch['status'], 'failed')
        self.reject_publish(batch)

    def test_install_stages_pending_bundle_when_live_app_supports_staged_swap(self):
        self.restarts, self.clock = [], 1_900_000_000.0
        first = self.built('first', 'a', needs_live=True)
        second = self.built('second', 'b', needs_live=True)
        self.install(first)
        live_before = self.installed_build_info()
        # Simulate live bundle running with SwitchboardStagedRestart support: install must NOT replace build/Switchboard.app.
        with patch.object(project, 'bundle_running_and_supports_staged_swap', return_value=True):
            result, _ = self.install(second, take_over=True, at=60)
        self.assertEqual(result['state'], 'waiting_for_restart')
        pending = self.repo / 'build/.pending/Switchboard.app'
        self.assertEqual(result['staged_pending'], str(pending))
        self.assertEqual(self.installed_build_info(), live_before)
        self.assertEqual((pending / 'Contents/Resources/build-info.json').read_text(), self.archived_build_info(second))
        attempt = json.loads((self.state / 'batches' / second['id'] / 'install-attempt.json').read_text())
        self.assertEqual(attempt['state'], 'staged')
        self.assertEqual(attempt['pending'], str(pending))

    def test_submit_files_patch_equivalence_no_index_mutation_and_omitted_dirty(self):
        import hashlib as _hashlib, os as _os, stat as _stat
        # Prepare a rich set of edge cases in a worktree without mutating .git/index during submit-files.
        (self.repo / 'to_delete.txt').write_text('delete me\n')
        (self.repo / 'rename_staged_old.txt').write_text('staged rename\n')
        (self.repo / 'rename_unstaged_old.txt').write_text('unstaged rename\n')
        self.git('add', 'to_delete.txt', 'rename_staged_old.txt', 'rename_unstaged_old.txt')
        self.git('commit', '-qm', 'add edge fixtures')
        base = self.git('rev-parse', 'HEAD').strip()

        # Modify tracked, delete, staged rename, unstaged rename, exec file, empty file, spaces+Cyrillic, symlink, binary, plus an omitted dirty file.
        (self.repo / 'a').write_text('tracked changed\n')
        (self.repo / 'to_delete.txt').unlink()
        self.git('mv', 'rename_staged_old.txt', 'rename_staged_new.txt')
        (self.repo / 'rename_unstaged_old.txt').rename(self.repo / 'rename_unstaged_new.txt')
        (self.repo / 'exec.sh').write_text('#!/bin/sh\necho ok\n')
        _os.chmod(self.repo / 'exec.sh', 0o755)
        (self.repo / 'empty.txt').write_bytes(b'')
        cyrillic_name = 'кириллица пробел.txt'
        (self.repo / cyrillic_name).write_text('привет мир\n')
        _os.symlink('a', self.repo / 'inrepo_link')
        binary_bytes = bytes(range(256))
        (self.repo / 'blob.bin').write_bytes(binary_bytes)
        (self.repo / 'b').write_text('unrelated dirty edit\n')

        index_path = self.repo / '.git/index'
        index_before = _hashlib.sha256(index_path.read_bytes()).hexdigest()

        # Symlinks are rejected explicitly (matching verification_snapshot.create_snapshot).
        with self.assertRaises(ValueError):
            project.validate_submit_file(self.repo, 'inrepo_link')

        files = [
            'a', 'to_delete.txt',
            'rename_staged_old.txt', 'rename_staged_new.txt',
            'rename_unstaged_old.txt', 'rename_unstaged_new.txt',
            'exec.sh', 'empty.txt', cyrillic_name, 'blob.bin',
        ]
        argv = ['verify-project.py', '--repo', str(self.repo), '--state-dir', str(self.state),
                'submit-files', '--title', 'Edge equivalence', '--base', 'HEAD', '--build', '--files', *files]
        buf = io.StringIO()
        with patch.object(sys, 'argv', argv), contextlib.redirect_stdout(buf):
            project.main()
        submitted = json.loads(buf.getvalue())
        self.assertEqual(submitted['omitted_dirty_files'], ['b', 'inrepo_link'])
        self.assertEqual(submitted['spec']['base'], base)
        # .git/index must not have been mutated by submit-files.
        self.assertEqual(_hashlib.sha256(index_path.read_bytes()).hexdigest(), index_before)

        # Materialize the batch and verify every single file's bytes, mode, and deletions.
        batch = self.run_batch()
        self.assertEqual(batch['status'], 'verified')
        checkout = self.state / 'worktree'
        self.assertEqual((checkout / 'a').read_text(), 'tracked changed\n')
        self.assertEqual((checkout / 'b').read_text(), 'base\n')  # omitted dirty edit excluded!
        self.assertFalse((checkout / 'to_delete.txt').exists())
        self.assertFalse((checkout / 'rename_staged_old.txt').exists())
        self.assertEqual((checkout / 'rename_staged_new.txt').read_text(), 'staged rename\n')
        self.assertFalse((checkout / 'rename_unstaged_old.txt').exists())
        self.assertEqual((checkout / 'rename_unstaged_new.txt').read_text(), 'unstaged rename\n')
        self.assertTrue(_stat.S_IMODE((checkout / 'exec.sh').stat().st_mode) & 0o111)
        self.assertEqual((checkout / 'empty.txt').read_bytes(), b'')
        self.assertEqual((checkout / cyrillic_name).read_text(), 'привет мир\n')
        self.assertEqual((checkout / 'blob.bin').read_bytes(), binary_bytes)

    def test_submit_files_dedup_retry_r2_owner_suffix_and_sigterm_recover(self):
        (self.repo / 'a').write_text('retry change\n')
        req_a = {'ANTIGRAVITY_CONVERSATION_ID': 'chat-a'}
        req_b = {'ANTIGRAVITY_CONVERSATION_ID': 'chat-b'}

        def call_sf(env_extra, *extra_args):
            argv = ['verify-project.py', '--repo', str(self.repo), '--state-dir', str(self.state),
                    'submit-files', '--title', 'Retry Task', '--base', 'HEAD', '--build', '--files', 'a', *extra_args]
            buf = io.StringIO()
            with patch.dict('os.environ', env_extra, clear=False), patch.object(sys, 'argv', argv), contextlib.redirect_stdout(buf):
                project.main()
            return json.loads(buf.getvalue())

        first = call_sf(req_a)
        tid1 = first['id']
        # Resolved base SHA prefix in ID.
        self.assertIn(self.base[:8], tid1)
        # Non-terminal same owner -> idempotent deduplication.
        dup = call_sf(req_a)
        self.assertEqual(dup['id'], tid1)
        self.assertTrue(dup.get('deduplicated'))
        # Foreign owner -> owner suffix -o<hash4>.
        foreign = call_sf(req_b)
        self.assertNotEqual(foreign['id'], tid1)
        self.assertIn('-o', foreign['id'])
        # Manual --id owned by another requester is refused.
        with self.assertRaises(ValueError):
            call_sf(req_b, '--id', tid1)

        # Simulate SIGTERM -> batch/task stuck running -> recover marks interrupted -> retry creates -r2 with previous_attempt.
        batch = self.queue.plan_batch(caller_requester={'antigravityConversation': 'chat-a'})
        self.queue.db.execute("UPDATE batches SET status='running' WHERE id=?", (batch['id'],))
        self.queue.db.execute("UPDATE tasks SET status='running' WHERE id=?", (tid1,))
        self.queue.recover()
        self.assertEqual(self.queue.status(tid1)['status'], 'interrupted')

        second = call_sf(req_a)
        self.assertEqual(second['id'], tid1 + '-r2')
        self.assertEqual(second['previous_attempt']['id'], tid1)
        self.assertEqual(second['previous_attempt']['status'], 'interrupted')

    def test_confirm_live_auto_assembled_and_confirm_before_restart_refused(self):
        first, _ = self.lease_fixture()
        executable = self.repo / 'build/Switchboard.app/Contents/MacOS/Switchboard'
        lease = self.queue.install_lease(self.clock)
        installed_at = int(lease['installed_at'])

        # 1. confirm-before-restart MUST FAIL (process started before install_lease.installed_at).
        with patch.object(project, 'find_running_pids', return_value=[4242]), \
             patch.object(project, 'process_identity', return_value=(str(executable), installed_at - 5)):
            with self.assertRaisesRegex(ValueError, 'predates install lease'):
                project.confirm_live(self.queue, self.state, first['id'], None,
                                     requester={'antigravityConversation': 'conv-a'},
                                     directives={'_restart_pending': False},
                                     repo=self.repo, checks=['Verified UI'])

        # 2. restart_pending == True MUST FAIL.
        with patch.object(project, 'find_running_pids', return_value=[4242]), \
             patch.object(project, 'process_identity', return_value=(str(executable), installed_at + 10)):
            with self.assertRaisesRegex(ValueError, 'restart is still pending'):
                project.confirm_live(self.queue, self.state, first['id'], None,
                                     requester={'antigravityConversation': 'conv-a'},
                                     directives={'_restart_pending': True},
                                     repo=self.repo, checks=['Verified UI'])

        # 3. Post-restart process with matching bundle succeeds and writes cli_auto_assembled evidence.
        with patch.object(project, 'find_running_pids', return_value=[4242]), \
             patch.object(project, 'process_identity', return_value=(str(executable), installed_at + 10)):
            out = project.confirm_live(self.queue, self.state, first['id'], None,
                                       requester={'antigravityConversation': 'conv-a'},
                                       directives={'_restart_pending': False},
                                       repo=self.repo, checks=['Verified UI', 'Checked logs'])
        self.assertEqual(out['compactVersion'], 1)
        self.assertEqual(out['status'], 'verified')
        self.assertIn('evidence_path', out)
        self.assertIn('origin_main_sha', out)
        saved = json.loads((self.state / 'batches' / first['id'] / 'live-evidence.json').read_text())
        self.assertEqual(saved['evidence_source'], 'cli_auto_assembled')
        self.assertEqual(saved['install_lease_at'], lease['installed_at'])
        self.assertEqual(saved['pid'], 4242)
        self.assertEqual(saved['checks'], ['Verified UI', 'Checked logs'])

    def test_publish_single_task_message_flag(self):
        self.submit('one')
        batch = self.run_batch()
        plans = []
        with patch('verification_snapshot.publish_plan', side_effect=lambda repo, plan, attempt: plans.append(plan) or {'state': 'published'}):
            res = project.publish_batch(self.queue, self.repo, self.state, batch['id'], None, self.base, 'main', message='Fix fixture cleanly')
        self.assertEqual(res['state'], 'published')
        commit_msg = self.git('log', '-1', '--format=%B', plans[0]['commits'][0]['commit']).strip()
        self.assertEqual(commit_msg, 'Fix fixture cleanly')
        self.assertEqual(self.queue.status('one')['status'], 'published')

    def test_end_to_end_fixing_failed_retry_rebinds_slot_for_install(self):
        self.restarts, self.clock = [], 1_900_000_000.0
        req = {'antigravityConversation': 'chat-rebind'}
        self.queue.acquire_slot(req, 'Rebind E2E', now=self.clock)
        # v1 fails
        self.submit('v1', file='a', after='broken', needs_live=True)
        self.queue.db.execute('INSERT OR REPLACE INTO task_requesters VALUES (?,?)', ('v1', json.dumps(req, sort_keys=True, separators=(',', ':'))))
        self.return_code = 1
        with patch.object(project, 'emit'):
            project.handle_run(self.queue, self.repo, self.state, False, req, None, self.clock + 1)
        self.assertEqual(self.queue.release_slot(self.clock + 2)['stage'], 'fixing')
        # v2 succeeds
        self.submit('v2', file='a', after='fixed', needs_live=True)
        self.queue.db.execute('INSERT OR REPLACE INTO task_requesters VALUES (?,?)', ('v2', json.dumps(req, sort_keys=True, separators=(',', ':'))))
        self.return_code = 0
        with patch.object(project, 'emit'):
            project.handle_run(self.queue, self.repo, self.state, False, req, None, self.clock + 10)
        b2 = self.queue.batch(self.queue.status('v2')['batch_id'])
        self.assertEqual(b2['status'], 'awaiting_live')
        self.assertEqual(self.queue.release_slot(self.clock + 15)['batch_id'], b2['id'])
        # install succeeds without SlotDisplaced!
        with patch.object(project.Path, 'home', return_value=Path(self.temp.name) / 'home'), \
             patch.object(project, 'request_restart', return_value={'restart': 'requested'}):
            res = project.install_batch(self.queue, self.repo, self.state, b2['id'], now=lambda: self.clock + 20, requester=req)
        self.assertEqual(res['state'], 'waiting_for_restart')

    # App code: needs_live default, stale-app report after publication, and install of a published batch.

    def submit_files(self, *args):
        argv = ['verify-project.py', '--repo', str(self.repo), '--state-dir', str(self.state),
                'submit-files', '--title', 'App code', *args]
        output = io.StringIO()
        with patch.object(sys, 'argv', argv), contextlib.redirect_stdout(output):
            project.main()
        return json.loads(output.getvalue())

    def test_submit_files_defaults_needs_live_and_build_for_app_code(self):
        (self.repo / 'Sources').mkdir()
        (self.repo / 'Sources/App.swift').write_text('let app = 1\n')
        (self.repo / 'a').write_text('script change\n')
        kinds = lambda response: [c['kind'] for c in response['spec']['checks']]

        app = self.submit_files('--verification-tests', '--files', 'Sources/App.swift', 'a')
        self.assertTrue(app['app_code'] and app['spec']['needs_live'])
        self.assertIn('Sources/App.swift', app['app_code_note'])
        self.assertIn('build', kinds(app))

        opted_out = self.submit_files('--build', '--no-live', '--files', 'Sources/App.swift')
        self.assertFalse(opted_out['spec']['needs_live'])
        self.assertIn('request_app_restart', opted_out['app_code_note'])

        other = self.submit_files('--verification-tests', '--files', 'a')
        self.assertFalse(other['app_code'] or other['spec']['needs_live'])
        self.assertNotIn('app_code_note', other)
        self.assertEqual(kinds(other), ['verification-tests'])
        self.assertTrue(self.submit_files('--build', '--needs-live', '--files', 'a')['spec']['needs_live'])

    def publishable(self, *files):
        """A verified `--no-live` batch for `files`, based on main."""
        self.restarts, self.clock = [], 1_900_000_000.0
        self.git('branch', '-M', 'main')
        for name in files:
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('changed by the task\n')
        self.submit_files('--build', '--no-live', '--files', *files)
        batch = self.run_batch()
        self.assertEqual(batch['status'], 'verified')
        return batch

    def publish_through(self, batch):
        with contextlib.redirect_stderr(io.StringIO()) as stderr:
            result = project.publish_batch(self.queue, self.repo, self.state, batch['id'], None, self.base, 'main', message='Publish it')
        self.assertEqual(result['state'], 'published')
        return result, stderr.getvalue()

    def test_publish_reports_a_stale_app_and_the_published_tip_installs(self):
        batch = self.publishable('Sources/App.swift')
        result, printed = self.publish_through(batch)
        self.assertEqual(result['installed_app']['state'], 'stale')
        self.assertIn(f"install {batch['id']}", result['installed_app']['next'])
        self.assertIn('request_app_restart', result['installed_app']['next'])
        self.assertIn('do not contain this change', result['installed_app']['note'])
        self.assertEqual(printed.strip(), result['installed_app']['note'])
        installed, _ = self.install(batch)
        self.assertEqual((installed['state'], installed['next']), ('waiting_for_restart', 'project_diagnostics app'))
        self.assertEqual(self.installed_build_info(), self.archived_build_info(batch))
        self.assertEqual(self.restarts, [batch['id']])
        self.assertEqual(self.install(batch)[0]['state'], 'waiting_for_restart')
        self.assertEqual(self.restarts, [batch['id'], batch['id']])
        self.assert_reinstall_recorded(batch)

    def test_publish_after_install_reports_the_app_as_installed(self):
        batch = self.publishable('Sources/App.swift')
        self.assertEqual(self.install(batch)[0]['next'], 'publish')
        result, printed = self.publish_through(batch)
        self.assertEqual(result['installed_app'], {'state': 'installed'})
        self.assertEqual(printed, '')
        self.assertEqual(self.queue.projection()['tasks'][-1]['commit'], result['plan']['head'])

    def test_publish_without_app_code_says_nothing_about_the_app(self):
        result, printed = self.publish_through(self.publishable('a'))
        self.assertNotIn('installed_app', result)
        self.assertEqual(printed, '')

    def refuse_published_install(self, batch):
        with self.assertRaisesRegex(ValueError, 'is published.*scripts/build-app.sh') as caught:
            self.install(batch)
        self.assertEqual(self.restarts, [])
        self.assertFalse((self.repo / 'build/Switchboard.app').exists())
        self.assertFalse((self.state / 'batches' / batch['id'] / 'install-attempt.json').exists())
        return str(caught.exception)

    def test_published_batch_behind_main_is_not_installed(self):
        batch = self.publishable('Sources/App.swift')
        self.publish_through(batch)
        published = self.remote_main
        # Another commit reached the remote; local main has not fetched it.
        self.remote_main = self.base
        self.assertIn('not the tip of main', self.refuse_published_install(batch))
        # A newer local commit that is not pushed yet.
        self.remote_main = published
        (self.repo / 'b').write_text('newer\n')
        self.git('commit', '-qam', 'newer')
        self.assertIn('not the tip of main', self.refuse_published_install(batch))

    def test_published_batch_without_an_artifact_names_the_build_step(self):
        batch = self.publishable('Sources/App.swift')
        shutil.rmtree(self.state / 'batches' / batch['id'] / 'artifact')
        result, _ = self.publish_through(batch)
        self.assertIn('scripts/build-app.sh', result['installed_app']['next'])
        self.assertIn('no archived native build', self.refuse_published_install(batch))

    def test_install_refusal_names_the_batch_status(self):
        self.submit('one')
        self.return_code = 1
        batch = self.run_batch()
        with self.assertRaisesRegex(ValueError, f"batch {batch['id']} is failed"):
            self.install_only(batch['id'])
        with self.assertRaisesRegex(ValueError, 'unknown batch'):
            self.install_only('missing')

    def install_only(self, batch_id):
        return project.install_batch(self.queue, self.repo, self.state, batch_id)


if __name__ == '__main__':
    unittest.main()
