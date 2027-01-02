#!/usr/bin/env python3
"""Lightweight queue tests; all checks use fake runners."""
import contextlib
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
import time
import subprocess
import sys
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('verification_queue', Path(__file__).with_name('verification_queue.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
project_spec = importlib.util.spec_from_file_location('verify_project', Path(__file__).with_name('verify-project.py'))
project = importlib.util.module_from_spec(project_spec)
project_spec.loader.exec_module(project)


class QueueTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.queue = module.VerificationQueue(self.temp.name)

    def tearDown(self):
        self.queue.close()
        self.temp.cleanup()

    def task(self, name, **values):
        task = dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')])
        task.update(values)
        return self.queue.submit(task)

    def test_batch_union_and_immutable_id(self):
        self.task('a')
        self.task('b', checks=[dict(kind='native-tests', filters=['One'])])
        batch = self.queue.plan_batch()['spec']
        self.assertEqual(batch['task_ids'], ['a', 'b'])
        self.assertEqual([c['kind'] for c in batch['checks']], ['build', 'native-tests'])
        with self.assertRaises(ValueError):
            self.task('a', snapshot_id='changed')
        logs = []
        result = self.queue.execute_next(lambda batch, check, log: logs.append(log) or 0)
        self.assertEqual(result['status'], 'verified')
        self.assertEqual(len(set(logs)), 2)
        self.assertTrue(all(p.exists() for p in logs))

    def test_all_web_tests(self):
        def command(*filters):
            return project.command_for({'kind': 'web-tests', 'filters': list(filters)})
        self.assertEqual(command('all'), (['npm', 'test'], 'Web'))
        self.assertEqual(command('src/a.test.ts'), (['npm', 'test', '--', 'src/a.test.ts'], 'Web'))
        for filters in ([], ['every'], ['src/../a.test.ts'], ['all', '../a.test.ts'], ['all', '--run']):
            with self.subTest(filters=filters), self.assertRaises(ValueError):
                command(*filters)
        # Two tasks of one batch: the whole suite covers the single file.
        for name, filters in (('a', ['all']), ('b', ['src/a.test.ts'])):
            self.task(name, checks=[{'kind': 'web-tests', 'filters': filters}])
        check, = self.queue.plan_batch()['spec']['checks']
        self.assertEqual(project.command_for(check), (['npm', 'test'], 'Web'))

    def test_dependency_failure_and_cancel(self):
        self.task('a')
        self.task('b', dependencies=['a'], restrictions={'isolated': True})
        self.task('c')
        self.queue.cancel('c')
        self.queue.execute_next(lambda *args: 1)
        self.queue.plan_batch()
        self.assertEqual(self.queue.status('b')['status'], 'blocked')
        self.assertEqual(self.queue.status('c')['status'], 'cancelled')

    def test_crash_is_not_replayed(self):
        self.task('a')
        def crash(*args):
            raise RuntimeError('lost runner')
        with self.assertRaises(RuntimeError):
            self.queue.execute_next(crash)
        self.assertEqual(self.queue.status('a')['status'], 'interrupted')
        self.assertIsNone(self.queue.execute_next(lambda *args: self.fail('replayed')))

    def test_dependent_ready_tasks_batch_topologically(self):
        self.task('a')
        self.task('b', dependencies=['a'])
        batch = self.queue.plan_batch()['spec']
        self.assertEqual(batch['task_ids'], ['a', 'b'])
        self.assertEqual([t['id'] for t in batch['tasks']], ['a', 'b'])

    def test_awaiting_live_dependency_waits(self):
        self.task('a', needs_live=True)
        self.queue.execute_next(lambda *args: 0)
        self.task('b', dependencies=['a'])
        self.assertIsNone(self.queue.plan_batch())
        self.assertEqual(self.queue.status('b')['status'], 'queued')
        self.assertEqual(self.queue.projection()['tasks'][-1]['status'], 'waiting_dependencies')

    def test_exact_resolved_cache(self):
        self.task('a')
        self.queue.execute_next(lambda *args: 0, resolve_identity=lambda batch: {'tree': 'one'})
        self.task('b')
        self.queue.execute_next(lambda *args: self.fail('exact result rerun'), resolve_identity=lambda batch: {'tree': 'one'})
        self.assertEqual(self.queue.status('b')['status'], 'verified')
        self.task('c')
        calls = []
        self.queue.execute_next(lambda *args: calls.append(True) or 0, resolve_identity=lambda batch: {'tree': 'two'})
        self.assertEqual(calls, [True])

    def test_admission_deferred_without_attempt(self):
        self.task('a')
        def runner(*args):
            self.fail('admission launched a check')
        def admit(batch):
            raise module.VerificationDeferred('host busy')
        runner.admit = admit
        batch = self.queue.execute_next(runner)
        self.assertEqual(batch['status'], 'planned')
        self.assertEqual(self.queue.status('a')['status'], 'planned')
        self.assertIsNone(self.queue.projection()['batches'][0]['started_at'])
        self.assertEqual(list((self.queue.root / 'logs').iterdir()), [])
        del runner.admit
        self.assertEqual(self.queue.execute_next(lambda *args: 0)['status'], 'verified')

    def test_mid_batch_deferral_never_replays_completed_build(self):
        self.task('a', checks=[dict(kind='build'), dict(kind='native-tests', filters=['One'])])
        calls = []
        def runner(batch, check, log):
            calls.append(check['kind'])
            if check['kind'] == 'native-tests':
                raise module.VerificationDeferred('host became busy')
            return 0
        batch = self.queue.execute_next(runner)
        self.assertEqual(batch['status'], 'blocked')
        self.assertIsNone(self.queue.execute_next(runner))
        self.assertEqual(calls, ['build', 'native-tests'])

    LANES = [dict(kind='build'), dict(kind='native-tests', filters=['One']), dict(kind='web-build'), dict(kind='verification-tests')]

    def test_lanes_run_together_and_keep_their_own_order(self):
        self.task('a', checks=self.LANES)
        together, ended, logs = threading.Barrier(3, timeout=30), [], []
        def runner(batch, check, log):
            if check['kind'] == 'native-tests':
                self.assertIn('build', ended)
            else:
                together.wait()
            logs.append(log.name)
            ended.append(check['kind'])
            return 0
        batch = self.queue.execute_next(runner)
        self.assertEqual(batch['status'], 'verified')
        self.assertEqual(sorted(logs), [f"{batch['id']}-{i:03d}-{kind}.log" for i, kind in
                                        enumerate(('build', 'native-tests', 'verification-tests', 'web-build'))])

    def test_a_failed_lane_waits_for_running_checks_and_starts_none(self):
        self.task('a', checks=[*self.LANES, dict(kind='web-tests', filters=['src/a.test.ts'])])
        together, calls = threading.Barrier(3, timeout=30), []
        def runner(batch, check, log):
            calls.append(check['kind'])
            together.wait()
            if check['kind'] != 'build':
                time.sleep(0.2)
            return int(check['kind'] != 'web-build')
        batch = self.queue.execute_next(runner)
        self.assertEqual((batch['status'], batch['detail']), ('failed', 'build returned 1; verification-tests returned 1'))
        self.assertEqual(sorted(calls), ['build', 'verification-tests', 'web-build'])

    def test_a_lane_without_room_runs_again_after_the_others(self):
        checks = [dict(kind='build'), dict(kind='web-build')]
        for name, room, status in (('a', True, 'verified'), ('b', False, 'blocked')):
            with self.subTest(name=name):
                self.task(name, checks=checks)
                together, calls = threading.Barrier(2, timeout=30), []
                def runner(batch, check, log):
                    calls.append(check['kind'])
                    if len(calls) <= 2:
                        together.wait()
                    if check['kind'] == 'web-build' and not (room and len(calls) == 3):
                        raise module.VerificationDeferred('host busy')
                    return 0
                self.assertEqual(self.queue.execute_next(runner)['status'], status)
                self.assertEqual(calls[2:], ['web-build'])

    def test_lanes_without_any_room_stay_planned(self):
        self.task('a', checks=self.LANES)
        def busy(*args):
            raise module.VerificationDeferred('host busy')
        batch = self.queue.execute_next(busy)
        self.assertEqual((batch['status'], batch['detail']), ('planned', 'host busy'))
        self.assertEqual(list((self.queue.root / 'logs').iterdir()), [])
        self.assertEqual(self.queue.execute_next(lambda *args: 0)['status'], 'verified')

    def test_a_conflict_in_one_lane_outranks_a_failure_in_another(self):
        self.task('a', checks=self.LANES)
        def runner(batch, check, log):
            if check['kind'] == 'web-build':
                raise module.VerificationConflict('patches collide')
            return 1
        with self.assertRaises(module.VerificationConflict):
            self.queue.execute_next(runner)
        self.assertEqual(self.queue.status('a')['status'], 'conflict')

    def test_lease_exclusion(self):
        other = module.VerificationQueue(self.temp.name)
        try:
            with self.queue.executor():
                with self.assertRaises(RuntimeError):
                    other.recover()
        finally:
            other.close()

    def test_child_retains_executor_lease(self):
        with self.queue.executor() as lease_fd:
            child = subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'],
                stdin=subprocess.PIPE, pass_fds=(lease_fd,))
        try:
            with self.assertRaises(RuntimeError):
                self.queue.recover()
        finally:
            child.communicate(timeout=5)
        self.queue.recover()

    def test_live_gate_and_projection(self):
        self.task('a', needs_live=True)
        self.queue.execute_next(lambda *args: 0)
        self.assertEqual(self.queue.status('a')['status'], 'awaiting_live')
        self.assertTrue((Path(self.temp.name) / 'status.json').exists())

    def test_invalid_check_and_no_cross_input_reuse(self):
        with self.assertRaises(ValueError):
            self.task('bad', checks=[dict(kind='shell')])
        self.task('a')
        self.queue.execute_next(lambda *args: 0)
        self.task('b')
        self.assertEqual(self.queue.status('b')['status'], 'queued')

    def test_recovery_after_abrupt_exit(self):
        self.task('a')
        batch = self.queue.plan_batch()
        self.queue.db.execute("UPDATE tasks SET status='running'")
        self.queue.db.execute("UPDATE batches SET status='running'")
        self.queue.recover()
        self.assertEqual(self.queue.status('a')['status'], 'interrupted')
        self.assertEqual(self.queue.batch(batch['id'])['status'], 'interrupted')


class ReleaseSlotAndWaitlistTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.queue = module.VerificationQueue(self.temp.name)
        self.req_a = {'antigravityConversation': 'conv-a'}
        self.req_b = {'claudeSession': 'sess-b'}
        self.req_c = {'codexThread': 'thread-c'}
        self.t = 1_700_000_000.0

    def tearDown(self):
        self.queue.close()
        self.temp.cleanup()

    def task(self, name, requester=None, **values):
        task = dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')])
        task.update(values)
        return self.queue.submit(task, requester=requester)

    def test_fifo_reservation_blocks_third_chat_from_jumping_queue(self):
        a = self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        self.assertEqual(a['state'], 'acquired')
        self.assertEqual(a['slot']['stage'], 'preparing')

        b = self.queue.acquire_slot(self.req_b, 'Task B', now=self.t + 5)
        self.assertEqual(b['state'], 'queued')
        self.assertEqual(b['position'], 1)

        # Deduplicate repeated wait from B without losing FIFO position.
        b2 = self.queue.acquire_slot(self.req_b, 'Task B v2', now=self.t + 10)
        self.assertEqual(b2['position'], 1)
        self.assertEqual(b2['entry']['id'], b['entry']['id'])

        # Release A -> slot automatically transitions to 'reserved' for B!
        rel = self.queue.release_slot_cmd(requester=self.req_a, now=self.t + 20)
        self.assertEqual(rel['state'], 'released')
        self.assertEqual(rel['next_slot']['stage'], 'reserved')
        self.assertEqual(rel['next_slot']['reserved_entry_id'], b['entry']['id'])

        # Chat C tries to acquire while reserved for B -> must enqueue behind B, not jump ahead!
        c = self.queue.acquire_slot(self.req_c, 'Task C', now=self.t + 25)
        self.assertEqual(c['state'], 'queued')
        self.assertEqual(c['position'], 2)

        # Chat B wakes and acquires -> promotes reserved -> preparing and removes its waitlist entry.
        b_acq = self.queue.acquire_slot(self.req_b, 'Task B v2', now=self.t + 30)
        self.assertEqual(b_acq['state'], 'acquired')
        self.assertEqual(b_acq['slot']['stage'], 'preparing')
        self.assertEqual([w['requester'] for w in self.queue.waitlist('live')], [self.req_c])

    def test_cas_displacement_blocks_old_holder_and_clears_install_lease(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        self.task('a-live', requester=self.req_a, needs_live=True)
        batch = self.queue.execute_next(lambda *args: 0, caller_requester=self.req_a)
        self.queue.advance_slot_stage(batch['id'], 'awaiting_restart', now=self.t + 10, requester=self.req_a)
        self.queue.record_install_lease(batch['id'], self.t + 10)

        # The app restarts; the live check then has 15 minutes (INSTALL_LEASE_LIMIT_SECONDS), after which B takes over.
        self.queue.reconcile_directives({'_app_alive': True, 'lastRestartAt': self.t + 20}, now=self.t + 30)
        later = self.t + 30 + module.INSTALL_LEASE_LIMIT_SECONDS + 1
        b = self.queue.acquire_slot(self.req_b, 'Task B', now=later)
        self.assertEqual(b['state'], 'acquired')
        self.assertEqual(b['displaced']['batch_id'], batch['id'])
        self.assertEqual(self.queue.status('a-live')['status'], 'blocked')
        self.assertIsNone(self.queue.install_lease(later))

        # Displaced owner A fails CAS ownership check.
        with self.assertRaises(module.SlotDisplaced):
            self.queue.check_slot_ownership(batch['id'], requester=self.req_a, now=later + 1)

    def test_restart_pending_pauses_awaiting_restart_expiry(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        self.task('a-live', requester=self.req_a, needs_live=True)
        batch = self.queue.execute_next(lambda *args: 0, caller_requester=self.req_a)
        self.queue.advance_slot_stage(batch['id'], 'awaiting_restart', now=self.t + 10, requester=self.req_a)

        later = self.t + 10 + module.INSTALL_LEASE_LIMIT_SECONDS + 60
        directives = {'schemaVersion': 1, '_app_alive': True, '_observer_active': True, '_restart_pending': True}
        b = self.queue.acquire_slot(self.req_b, 'Task B', now=later, directives=directives)
        self.assertEqual(b['state'], 'queued')
        self.assertEqual(self.queue.release_slot(later)['batch_id'], batch['id'])

    def write_directives(self, alive_at, **extra):
        path = Path(self.temp.name) / 'host-directives.json'
        path.write_text(json.dumps({'schemaVersion': 1, 'appPid': 7, 'supportsQueueWake': True, 'observerAliveAt': alive_at, **extra}))

    def read_directives(self, now, alive=True):
        return module.read_host_directives(self.temp.name, now=now, pid_alive=lambda pid: alive)

    def awaiting(self, stage):
        """Chat A holds the slot in `stage` from `self.t` with an installed batch."""
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        self.task('a-live', requester=self.req_a, needs_live=True)
        batch = self.queue.execute_next(lambda *args: 0, caller_requester=self.req_a)['id']
        self.queue.advance_slot_stage(batch, stage, now=self.t, requester=self.req_a)
        self.queue.record_install_lease(batch, self.t)
        return batch

    def test_restart_wait_survives_a_stopped_app_and_stale_directives(self):
        batch = self.awaiting('awaiting_restart')
        self.write_directives(self.t, restartPending=True)
        later = self.t + module.INSTALL_LEASE_LIMIT_SECONDS + 60
        stale, stopped = self.read_directives(later), self.read_directives(self.t + 30, alive=False)
        self.assertEqual((stale['_app_alive'], stopped['_app_alive']), (False, False))
        for directives in (None, stale, stopped):
            with self.subTest(directives=directives):
                answer = self.queue.acquire_slot(self.req_b, 'Task B', now=later, directives=directives, claim_expired=True)
                self.assertEqual(answer['state'], 'queued')
                slot = self.queue.release_slot(later)
                self.assertEqual((slot['batch_id'], slot['expired']), (batch, False))
                self.assertEqual(self.queue.status('a-live')['status'], 'awaiting_live')

    def test_install_wait_survives_a_pending_restart_and_a_busy_holder_up_to_the_cap(self):
        for name, live in (('pending', {'restartPending': True}), ('busy', {'busyChatRequesters': [self.req_a]})):
            with self.subTest(name):
                self.tearDown()
                self.setUp()
                batch = self.awaiting('awaiting_install')
                self.write_directives(self.t + 9 * 60, **live)
                self.queue.reconcile_directives(self.read_directives(self.t + 9 * 60), now=self.t + 9 * 60)
                # Eleven minutes after the build the app is down, so its directives prove nothing any more.
                at = self.t + 11 * 60 + 1
                self.assertEqual(self.queue.acquire_slot(self.req_b, 'Task B', now=at, directives=self.read_directives(at, alive=False))['state'], 'queued')
                self.assertEqual(self.queue.release_slot(at)['batch_id'], batch)
                capped = self.t + module.BUSY_HARD_CAP_SECONDS
                self.write_directives(capped, **live)
                self.assertEqual(self.queue.reclaim_reason(self.queue.release_slot(capped), capped, self.read_directives(capped)), 'expired')

    def test_live_check_time_starts_when_the_app_has_restarted(self):
        batch = self.awaiting('awaiting_restart')
        at = self.t + 40 * 60
        self.assertEqual(self.queue.release_slot(self.t)['restart_paused_at'], self.t)
        # Neither a restart before the installation nor one that is still pending ends the pause.
        for extra in ({'lastRestartAt': self.t}, {'lastRestartAt': self.t + 1, 'restartPending': True}, {'lastRestartAt': 'soon'}):
            self.write_directives(at, **extra)
            self.queue.reconcile_directives(self.read_directives(at), now=at)
            self.assertIsNotNone(self.queue.release_slot(at)['restart_paused_at'], extra)
        self.assertEqual(self.queue.install_lease(at)['expires_at'], self.t + module.RESTART_WAIT_HARD_CAP_SECONDS)
        self.write_directives(at, lastRestartAt=at - 5)
        self.queue.reconcile_directives(self.read_directives(at), now=at)
        slot, limit = self.queue.release_slot(at), at + module.INSTALL_LEASE_LIMIT_SECONDS
        self.assertEqual((slot['restart_paused_at'], slot['expires_at'], slot['expired']), (None, limit, False))
        self.assertEqual((self.queue.install_lease(at)['expires_at'], project.lease_view(self.queue, limit - 1)['holds']), (limit, True))
        self.assertTrue(project.lease_view(self.queue, limit)['expired'])
        self.queue.check_slot_ownership(batch, requester=self.req_a, now=limit - 1)
        self.queue.advance_slot_stage(batch, 'publishing', now=limit - 1, requester=self.req_a)
        self.assertIsNone(self.queue.release_slot(limit)['restart_paused_at'])

    def test_restart_wait_ends_at_the_cap(self):
        cap = module.RESTART_WAIT_HARD_CAP_SECONDS
        for name, directives in (('no app', None), ('pending', {'_app_alive': True, '_restart_pending': True}),
                                 ('late restart', {'_app_alive': True, 'lastRestartAt': self.t + cap - 1})):
            with self.subTest(name):
                self.tearDown()
                self.setUp()
                batch = self.awaiting('awaiting_restart')
                # The holder asks again, which must not move the cap.
                self.queue.acquire_slot(self.req_a, 'Task A', now=self.t + 60)
                waiting = self.queue.acquire_slot(self.req_b, 'Task B', now=self.t + cap - 1)['entry']
                generation = self.queue.release_slot(self.t)['generation']
                self.queue.reconcile_directives(directives, now=self.t + cap)
                task = self.queue.status('a-live')
                self.assertEqual((self.queue.batch(batch)['status'], task['status'], task['detail']),
                                 ('stale_restart_wait', 'blocked', 'Slot displaced: stale_restart_wait'))
                self.assertIsNone(self.queue.install_lease(self.t + cap))
                slot = self.queue.release_slot(self.t + cap)
                self.assertEqual((slot['stage'], slot['reserved_entry_id'], slot['restart_paused_at']), ('reserved', waiting['id'], None))
                self.assertGreater(slot['generation'], generation)
                with self.assertRaises(module.SlotDisplaced):
                    self.queue.check_slot_ownership(batch, requester=self.req_a, now=self.t + cap)

    def test_a_confirmed_batch_keeps_its_state_at_the_cap(self):
        batch = self.awaiting('awaiting_restart')
        self.queue.transition('a-live', 'verified')
        at = self.t + module.RESTART_WAIT_HARD_CAP_SECONDS
        self.queue.reconcile_directives(None, now=at)
        self.assertEqual((self.queue.batch(batch)['status'], self.queue.release_slot(at)), ('verified', None))

    def test_the_agent_kind_names_the_only_session_of_a_requester(self):
        env = {'CLAUDE_CODE_SESSION_ID': 'c', 'ANTIGRAVITY_CONVERSATION_ID': 'a', 'CODEX_THREAD_ID': 'x'}
        capture = lambda kind: module.capture_requester({**env, 'SWITCHBOARD_AGENT_KIND': kind})
        self.assertEqual([capture(kind) for kind in ('claude', 'antigravity', 'codex')],
                         [{'claudeSession': 'c'}, {'antigravityConversation': 'a'}, {'codexThread': 'x'}])
        self.assertIsNone(module.capture_requester({'CLAUDE_CODE_SESSION_ID': 'c', 'SWITCHBOARD_AGENT_KIND': 'codex'}))
        everything = {'claudeSession': 'c', 'antigravityConversation': 'a', 'codexThread': 'x'}
        self.assertEqual([module.capture_requester(env), capture('future')], [everything, everything])

    def test_a_holder_recorded_with_an_inherited_session_keeps_its_slot_and_its_turn(self):
        inherited = {'claudeSession': 'of-another-chat'}
        old_a, old_b = {**self.req_a, **inherited}, {**self.req_b, 'codexThread': 'old'}
        self.queue.acquire_slot(old_a, 'Task A', now=self.t)
        self.task('a-live', requester=old_a, needs_live=True)
        batch = self.queue.plan_batch(caller_requester=old_a)['id']
        self.assertEqual(self.queue.acquire_slot(self.req_a, 'Task A', now=self.t + 1, stage='building', batch_id=batch)['slot']['batch_id'], batch)
        busy = {'_app_alive': True, 'busyChatRequesters': [self.req_a]}
        self.queue.advance_slot_stage(batch, 'fixing', now=self.t + 1, requester=self.req_a)
        self.queue.reconcile_directives(busy, now=self.t + 12 * 60)
        self.assertFalse(self.queue.release_slot(self.t + 12 * 60)['expired'])
        self.assertEqual(self.queue.acquire_slot(old_b, 'Task B', now=self.t + 2)['state'], 'queued')
        self.assertEqual(self.queue.release_slot_cmd(requester=self.req_a, now=self.t + 3)['next_slot']['stage'], 'reserved')
        self.assertEqual(self.queue.acquire_slot(self.req_c, 'Task C', now=self.t + 4)['state'], 'queued')
        self.assertEqual(self.queue.acquire_slot(self.req_b, 'Task B', now=self.t + 5)['state'], 'acquired')
        self.assertEqual([w['requester'] for w in self.queue.waitlist()], [self.req_c])
        self.assertEqual(self.queue.dequeue_waitlist(requester={**self.req_c, 'claudeSession': 'inherited'}, now=self.t + 6)['removed'], 1)

    def test_an_older_v3_database_gets_the_new_column(self):
        self.awaiting('awaiting_restart')
        self.queue.db.execute('ALTER TABLE release_slot DROP COLUMN restart_paused_at')
        for _ in range(2):
            self.queue.close()
            self.queue = module.VerificationQueue(self.temp.name)
            slot = self.queue.release_slot(self.t)
            self.assertEqual((slot['stage'], slot['restart_paused_at']), ('awaiting_restart', None))
            self.assertEqual(self.queue.db.execute('PRAGMA user_version').fetchone()[0], 3)

    def test_busy_holder_extends_preparing_up_to_hard_cap(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        directives = {'schemaVersion': 1, '_app_alive': True, '_observer_active': True, '_restart_pending': False,
                      'busyChatRequesters': [self.req_a]}
        # At +12 min (> 10 min preparing TTL), busy holder is still extended.
        self.queue.reconcile_directives(directives, now=self.t + 12 * 60)
        self.assertFalse(self.queue.release_slot(self.t + 12 * 60)['expired'])
        # Past 30 min hard cap, slot expires even if busy.
        self.queue.reconcile_directives(directives, now=self.t + 31 * 60)
        self.assertTrue(self.queue.release_slot(self.t + 31 * 60)['expired'])

    def test_demotion_gives_second_chance_then_marks_missed(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        b = self.queue.acquire_slot(self.req_b, 'Task B', now=self.t + 1)
        c = self.queue.acquire_slot(self.req_c, 'Task C', now=self.t + 2)
        self.queue.release_slot_cmd(requester=self.req_a, now=self.t + 10)
        gen = self.queue.release_slot(self.t + 10)['generation']

        # 1st demotion of B -> moves B to back of queue (attempts=1), reserves C.
        self.queue.reconcile_directives({'demotedWaitlistIds': [{'id': b['entry']['id'], 'generation': gen, 'at': self.t + 200}]}, now=self.t + 200)
        slot = self.queue.release_slot(self.t + 200)
        self.assertEqual(slot['reserved_entry_id'], c['entry']['id'])
        wl = self.queue.waitlist('live')
        self.assertEqual([w['id'] for w in wl], [c['entry']['id'], b['entry']['id']])
        self.assertEqual(wl[1]['attempts'], 1)
        self.assertEqual(wl[1]['status'], 'waiting')

        # 2nd demotion of B -> marks B as missed.
        self.queue.reconcile_directives({'demotedWaitlistIds': [{'id': b['entry']['id'], 'generation': slot['generation'], 'at': self.t + 400}]}, now=self.t + 400)
        b_row = next(w for w in self.queue.waitlist('live') if w['id'] == b['entry']['id'])
        self.assertEqual(b_row['status'], 'missed')
        self.assertEqual(b_row['attempts'], 2)

    def test_host_directives_force_release_and_corrupt_file_ignored(self):
        slot = self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)['slot']
        b = self.queue.acquire_slot(self.req_b, 'Task B', now=self.t + 1)['entry']
        self.queue.reconcile_directives({
            'forceReleasedSlots': [{'slot_id': slot['slot_id'], 'reason': 'crashed_executor', 'at': self.t + 5}],
            'reservedWaitlist': {'entry_id': b['id'], 'generation': slot['generation'] + 1, 'expires_at': self.t + 185},
        }, now=self.t + 5)
        new_slot = self.queue.release_slot(self.t + 5)
        self.assertEqual(new_slot['stage'], 'reserved')
        self.assertEqual(new_slot['reserved_entry_id'], b['id'])

        # Malformed and oversized host-directives.json are safely ignored.
        path = Path(self.temp.name) / 'host-directives.json'
        path.write_text('{broken')
        self.assertIsNone(module.read_host_directives(self.temp.name, now=self.t))
        path.write_text(' ' * (module.HOST_DIRECTIVES_MAX_BYTES + 10))
        self.assertIsNone(module.read_host_directives(self.temp.name, now=self.t))

    def test_rolled_back_batch_is_blocked_and_frees_the_slot_once(self):
        def verified_batch(name):
            self.queue.submit(dict(id=name, base='base', snapshot_id='s-' + name, checks=[dict(kind='build')], needs_live=True))
            return self.queue.execute_next(lambda *args: 0)['id']
        batch, other = verified_batch('one'), verified_batch('two')
        self.queue.record_install_lease(batch, self.t)
        self.queue.db.execute('DELETE FROM release_slot')
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t, stage='awaiting_restart', batch_id=batch)
        waiting = self.queue.acquire_slot(self.req_b, 'Task B', now=self.t + 1)['entry']
        generation = self.queue.release_slot(self.t)['generation']
        directives = {'rolledBackBatches': ['junk', {'batch_id': 7}, {'batch_id': 'unknown', 'reason': 'x', 'at': 1},
                                            {'batch_id': batch, 'reason': 'crash_loop', 'at': self.t + 2}]}
        self.queue.reconcile_directives(directives, now=self.t + 2)
        self.assertEqual((self.queue.status('one')['status'], self.queue.status('one')['detail']), ('blocked', 'Rolled back: crash_loop'))
        self.assertEqual((self.queue.batch(batch)['status'], self.queue.batch(batch)['detail']), ('blocked', 'Rolled back: crash_loop'))
        self.assertEqual(self.queue.batch(other)['status'], 'awaiting_live')
        self.assertIsNone(self.queue.install_lease(self.t + 2))
        slot = self.queue.release_slot(self.t + 2)
        self.assertEqual((slot['stage'], slot['reserved_entry_id']), ('reserved', waiting['id']))
        self.assertGreater(slot['generation'], generation)
        # The app repeats the directive until it sees the result.
        self.queue.reconcile_directives(directives, now=self.t + 3)
        self.assertEqual(self.queue.release_slot(self.t + 3), slot)

    def test_v1_migration_synthesizes_slot_from_install_lease(self):
        with tempfile.TemporaryDirectory() as d:
            q1 = module.VerificationQueue(d)
            q1.submit(dict(id='t1', base='base', snapshot_id='s1', checks=[dict(kind='build')], needs_live=True))
            batch = q1.execute_next(lambda *args: 0)
            q1.record_install_lease(batch['id'], self.t)
            # Simulate a v1 DB before upgrade: clear release_slot and reset user_version to 1.
            q1.db.execute('DELETE FROM release_slot')
            q1.db.execute('PRAGMA user_version = 1')
            q1.close()

            q2 = module.VerificationQueue(d)
            try:
                slot = q2.release_slot(self.t + 5)
                self.assertIsNotNone(slot)
                self.assertEqual(slot['stage'], 'awaiting_restart')
                self.assertEqual(slot['batch_id'], batch['id'])
            finally:
                q2.close()

    def test_non_live_plan_does_not_steal_other_chats_live_task(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        self.task('a-live', requester=self.req_a, needs_live=True)
        self.task('b-non-live', requester=self.req_b, needs_live=False)
        batch = self.queue.plan_batch(caller_requester=self.req_b, allow_live=False)
        self.assertIsNotNone(batch)
        self.assertEqual(batch['spec']['task_ids'], ['b-non-live'])
        self.assertEqual(self.queue.status('a-live')['status'], 'queued')

    def test_manual_null_requester_holder_respected_by_agent_chats(self):
        m = self.queue.acquire_slot(None, 'Manual run', now=self.t)
        self.assertEqual(m['state'], 'acquired')
        self.assertIsNone(m['slot']['holder_requester'])
        # Agent chat cannot steal active manual slot.
        a = self.queue.acquire_slot(self.req_a, 'Chat A', now=self.t + 10)
        self.assertEqual(a['state'], 'queued')
        # Manual release frees slot and reserves Chat A.
        rel = self.queue.release_slot_cmd(requester=None, now=self.t + 20)
        self.assertEqual(rel['state'], 'released')
        self.assertEqual(rel['next_slot']['reserved_entry_id'], a['entry']['id'])

    def test_rebind_after_failed_batch_for_all_four_real_chat_fixtures(self):
        # All 4 real chats that hit SlotDisplaced after (stage='fixing', status='failed').
        fixtures = [
            ('307ebfaf', 'a71366df'),
            ('8dcfed78', 'b3bd72ee'),
            ('bee3b948', '4db32518'),
            ('c8d5f8ad', 'de668935'),
        ]
        for chat_id, old_label in fixtures:
            with self.subTest(chat=chat_id, old=old_label):
                with tempfile.TemporaryDirectory() as d:
                    q = module.VerificationQueue(d)
                    try:
                        req = {'antigravityConversation': chat_id}
                        acq = q.acquire_slot(req, f'Fix {chat_id}', now=self.t)
                        gen0 = acq['slot']['generation']
                        q.submit(dict(id=f'{old_label}-v1', base='base', snapshot_id='s1', checks=[dict(kind='build')], needs_live=True), requester=req)
                        b1 = q.execute_next(lambda *args: 1, caller_requester=req)
                        self.assertEqual(b1['status'], 'failed')
                        q.advance_slot_stage(b1['id'], 'fixing', now=self.t + 5, requester=req)
                        self.assertEqual(q.release_slot(self.t + 5)['batch_id'], b1['id'])

                        # Retry v2: acquire_slot(stage='building') + execute_next + advance_slot_stage('awaiting_install').
                        q.submit(dict(id=f'{old_label}-v2', base='base', snapshot_id='s2', checks=[dict(kind='build')], needs_live=True), requester=req)
                        acq2 = q.acquire_slot(req, f'Fix {chat_id}', now=self.t + 10, stage='building')
                        self.assertEqual(acq2['state'], 'acquired')
                        self.assertIsNone(acq2['slot']['batch_id'])
                        self.assertEqual(acq2['slot']['generation'], gen0)
                        b2 = q.execute_next(lambda *args: 0, caller_requester=req)
                        self.assertEqual(b2['status'], 'awaiting_live')
                        slot = q.advance_slot_stage(b2['id'], 'awaiting_install', now=self.t + 20, requester=req)
                        self.assertEqual(slot['batch_id'], b2['id'])
                        self.assertEqual(slot['stage'], 'awaiting_install')
                        self.assertEqual(slot['generation'], gen0)
                        # Ownership check passes for b2!
                        q.check_slot_ownership(b2['id'], requester=req, now=self.t + 21)
                    finally:
                        q.close()

    def test_direct_advance_rebind_and_refusals(self):
        self.assertEqual(module.REBINDABLE_TERMINAL, module.TERMINAL - frozenset(('verified', 'published')))
        acq = self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        gen0 = acq['slot']['generation']
        self.task('a-v1', requester=self.req_a, needs_live=True)
        b1 = self.queue.execute_next(lambda *args: 1, caller_requester=self.req_a)
        self.queue.advance_slot_stage(b1['id'], 'fixing', now=self.t + 5, requester=self.req_a)

        self.task('a-v2', requester=self.req_a, needs_live=True)
        b2 = self.queue.execute_next(lambda *args: 0, caller_requester=self.req_a)
        # Disallowed target stages (publishing / awaiting_restart) must NOT rebind even for the same owner.
        for bad_stage in ('publishing', 'awaiting_restart'):
            unchanged = self.queue.advance_slot_stage(b2['id'], bad_stage, now=self.t + 10, requester=self.req_a)
            self.assertEqual(unchanged['batch_id'], b1['id'])
            self.assertEqual(unchanged['stage'], 'fixing')
        # Foreign requester cannot rebind.
        unchanged = self.queue.advance_slot_stage(b2['id'], 'awaiting_install', now=self.t + 11, requester=self.req_b)
        self.assertEqual(unchanged['batch_id'], b1['id'])
        # Active install lease on old_batch blocks rebind.
        self.queue.db.execute("UPDATE tasks SET status='awaiting_live' WHERE id='a-v1'")
        self.queue.record_install_lease(b1['id'], self.t + 12)
        unchanged = self.queue.advance_slot_stage(b2['id'], 'awaiting_install', now=self.t + 13, requester=self.req_a)
        self.assertEqual(unchanged['batch_id'], b1['id'])
        self.queue.db.execute("UPDATE tasks SET status='failed' WHERE id='a-v1'")
        self.queue.restore_install_lease(None)
        # Valid direct rebind into awaiting_install succeeds without bumping generation.
        rebound = self.queue.advance_slot_stage(b2['id'], 'awaiting_install', now=self.t + 15, requester=self.req_a)
        self.assertEqual(rebound['batch_id'], b2['id'])
        self.assertEqual(rebound['stage'], 'awaiting_install')
        self.assertEqual(rebound['generation'], gen0)

    def test_rebind_refused_when_old_batch_is_running_with_recover_hint(self):
        self.queue.acquire_slot(self.req_a, 'Task A', now=self.t)
        self.task('a-v1', requester=self.req_a, needs_live=True)
        b1 = self.queue.plan_batch(caller_requester=self.req_a)
        self.queue.db.execute("UPDATE batches SET status='running' WHERE id=?", (b1['id'],))
        self.queue.db.execute("UPDATE tasks SET status='running' WHERE id='a-v1'")
        self.queue.advance_slot_stage(b1['id'], 'building', now=self.t + 5, requester=self.req_a)
        with self.assertRaises(module.SlotDisplaced) as caught:
            self.queue.acquire_slot(self.req_a, 'Task A', now=self.t + 10, stage='building')
        self.assertIn('recover', str(caught.exception))

    def test_status_names_the_requester_and_the_published_commit(self):
        self.task('a', requester=self.req_a)
        self.task('b')
        self.queue.execute_next(lambda *args: 0)
        self.assertNotIn('commit', self.queue.projection()['tasks'][0])
        self.queue.transition('a', 'published', 'ok', commit='c' * 40)
        published, other = json.loads((self.queue.root / 'status.json').read_text())['tasks']
        self.assertEqual((published['requester'], published['commit']), (self.req_a, 'c' * 40))
        self.assertFalse({'requester', 'commit'} & set(other))

    def test_mixed_version_db_and_status_json_compatibility(self):
        repo_root = Path(__file__).resolve().parent.parent
        res = subprocess.run(['git', '-C', str(repo_root), 'show', 'HEAD:scripts/verification_queue.py'],
                             capture_output=True, text=True)
        if res.returncode != 0:
            self.skipTest('HEAD:scripts/verification_queue.py unavailable')
        with tempfile.TemporaryDirectory() as d:
            old_mod_path = Path(d) / 'old_vq.py'
            old_mod_path.write_text(res.stdout, encoding='utf-8')
            old_spec = importlib.util.spec_from_file_location('old_verification_queue', old_mod_path)
            old_mod = importlib.util.module_from_spec(old_spec)
            old_spec.loader.exec_module(old_mod)

            state = Path(d) / 'state'
            q_old = old_mod.VerificationQueue(state)
            try:
                q_old.acquire_slot(self.req_a, 'Old Task', now=self.t)
                q_old.submit(dict(id='old-1', base='base', snapshot_id='s1', checks=[dict(kind='build')], needs_live=True), requester=self.req_a)
                b1 = q_old.execute_next(lambda *args: 1, caller_requester=self.req_a)
                q_old.advance_slot_stage(b1['id'], 'fixing', now=self.t + 5, requester=self.req_a)
            finally:
                q_old.close()

            # New module reads old DB and performs rebind without schema migration.
            q_new = module.VerificationQueue(state)
            try:
                self.assertEqual(q_new.release_slot(self.t + 6)['batch_id'], b1['id'])
                q_new.submit(dict(id='new-2', base='base', snapshot_id='s2', checks=[dict(kind='build')], needs_live=True), requester=self.req_a)
                q_new.acquire_slot(self.req_a, 'New Task', now=self.t + 10, stage='building')
                b2 = q_new.execute_next(lambda *args: 0, caller_requester=self.req_a)
                q_new.advance_slot_stage(b2['id'], 'awaiting_install', now=self.t + 15, requester=self.req_a)
                status_json = __import__('json').loads((state / 'status.json').read_text())
                self.assertEqual(status_json['schemaVersion'], 1)
                self.assertEqual(status_json['release_slot']['batch_id'], b2['id'])
            finally:
                q_new.close()

            # Old module can still read the DB written by the new module.
            q_old2 = old_mod.VerificationQueue(state)
            try:
                proj = q_old2.projection(now=self.t + 20)
                self.assertEqual(proj['schemaVersion'], 1)
                self.assertEqual(proj['release_slot']['batch_id'], b2['id'])
            finally:
                q_old2.close()

    def test_prune_batches_respects_active_leases_ttl_lru_and_cleans_results_and_orphans(self):
        now = time.time()

        def make_batch(task_id, outcome='failed', age_days=0.0, needs_live=False, record_cache=False):
            self.task(task_id, needs_live=needs_live)
            batch = self.queue.execute_next(lambda *args: 0 if outcome in ('verified', 'awaiting_live', 'published') else 1)
            bid = batch['id']
            bdir = self.queue.root / 'batches' / bid
            (bdir / 'artifact').mkdir(parents=True, exist_ok=True)
            (bdir / 'artifact' / 'dummy.bin').write_bytes(b'123')
            (self.queue.root / 'logs' / f'{bid}-0-build.log').write_text('log')
            if outcome == 'published':
                self.queue.transition(task_id, 'published', 'ok')
            if record_cache:
                self.queue.record_result(bid, f'snap-{task_id}')
            ts = now - age_days * 86400.0
            with self.queue.transaction():
                self.queue.db.execute('UPDATE state_times SET updated=?, finished=? WHERE entity=?', (ts, ts, 'batch:' + bid))
            return bid

        # Protected: awaiting_live + install_lease
        b_live = make_batch('t-live', outcome='awaiting_live', age_days=30.0, needs_live=True)
        self.queue.record_install_lease(b_live, now - 30 * 86400.0)
        # Protected: recent un-published verified batch (within TTL)
        b_verified_recent = make_batch('t-ver', outcome='verified', age_days=2.0)
        # Candidate: 2 recent published batches (keep_recent=1 keeps only the newest)
        b_pub_new = make_batch('t-pub-new', outcome='published', age_days=1.0, record_cache=True)
        b_pub_lru = make_batch('t-pub-lru', outcome='published', age_days=3.0, record_cache=True)
        # Candidate: expired failed batch (older than 7 days)
        b_expired = make_batch('t-exp', outcome='failed', age_days=10.0)

        # Orphaned dirs: one old (should prune), one fresh (should keep)
        orphan_old = self.queue.root / 'batches' / 'orphan-old'
        orphan_old.mkdir(parents=True)
        os.utime(orphan_old, (now - 7200, now - 7200))
        orphan_fresh = self.queue.root / 'batches' / 'orphan-fresh'
        orphan_fresh.mkdir(parents=True)

        dry = self.queue.prune_batches(keep_recent=1, max_age_days=7.0, now=now, dry_run=True)
        self.assertEqual(set(dry['pruned_batches']), {b_pub_lru, b_expired})
        self.assertEqual(dry['pruned_orphans'], ['orphan-old'])
        self.assertTrue((self.queue.root / 'batches' / b_pub_lru).exists())

        res = self.queue.prune_batches(keep_recent=1, max_age_days=7.0, now=now, dry_run=False)
        self.assertEqual(set(res['pruned_batches']), {b_pub_lru, b_expired})
        self.assertEqual(res['pruned_orphans'], ['orphan-old'])
        self.assertEqual(res['removed_logs'], dry['removed_logs'])
        self.assertGreaterEqual(res['removed_logs'], 2)

        # Protected and newest kept
        for kept in (b_live, b_verified_recent, b_pub_new):
            self.assertTrue((self.queue.root / 'batches' / kept).is_dir())
        self.assertTrue(orphan_fresh.is_dir())

        # Pruned dirs, logs, and stale results cache entries removed
        for gone in (b_pub_lru, b_expired):
            self.assertFalse((self.queue.root / 'batches' / gone).exists())
            self.assertEqual(list((self.queue.root / 'logs').glob(f'{gone}-*')), [])
        self.assertFalse(orphan_old.exists())
        row_lru = self.queue.db.execute('SELECT 1 FROM results WHERE batch_id=?', (b_pub_lru,)).fetchone()
        row_new = self.queue.db.execute('SELECT 1 FROM results WHERE batch_id=?', (b_pub_new,)).fetchone()
        self.assertIsNone(row_lru)
        self.assertIsNotNone(row_new)

    def published_batch(self, task_id, finished_at):
        self.task(task_id)
        batch_id = self.queue.execute_next(lambda *args: 0)['id']
        (self.queue.root / 'batches' / batch_id).mkdir(parents=True)
        with self.queue.transaction():
            self.queue.db.execute("UPDATE batches SET status='published' WHERE id=?", (batch_id,))
            self.queue.db.execute("UPDATE tasks SET status='published' WHERE id=?", (task_id,))
            self.queue.db.execute('UPDATE state_times SET updated=?, finished=? WHERE entity=?',
                                  (finished_at, finished_at, 'batch:' + batch_id))
        return batch_id

    def test_prune_batches_skips_while_the_executor_works(self):
        now = time.time()
        batch_id = self.published_batch('t-old', now - 30 * 86400)
        directory = self.queue.root / 'batches' / batch_id
        with open(self.queue.root / 'executor.lock', 'a') as holder:
            for mode in (fcntl.LOCK_EX, fcntl.LOCK_SH):
                fcntl.flock(holder, mode)
                for dry_run in (True, False):
                    self.assertEqual(self.queue.prune_batches(keep_recent=0, now=now, dry_run=dry_run),
                                     {'pruned_batches': [], 'pruned_orphans': [], 'removed_logs': 0, 'kept_batches': 0,
                                      'dry_run': dry_run, 'skipped': 'executor_busy'})
            self.assertTrue(directory.is_dir())
        result = self.queue.prune_batches(keep_recent=0, now=now)
        self.assertEqual(result['pruned_batches'], [batch_id])
        self.assertNotIn('skipped', result)
        self.assertFalse(directory.exists())

    def test_prune_batches_holds_the_executor_lock_without_a_lease(self):
        self.published_batch('t-old', time.time() - 30 * 86400)
        observed = []

        def remove(path, **kwargs):
            with open(self.queue.root / 'executor.lock', 'a') as probe:
                try:
                    fcntl.flock(probe, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    observed.append('free')
                except BlockingIOError:
                    observed.append('held')
            observed.append(self.queue.db.execute('SELECT COUNT(*) FROM lease').fetchone()[0])

        with patch.object(module.shutil, 'rmtree', side_effect=remove):
            self.queue.prune_batches(keep_recent=0)
        self.assertEqual(observed, ['held', 0])
        with self.queue.executor():
            pass

    def test_prune_batches_protects_only_the_latest_published_batch_for_15_minutes(self):
        now = time.time()
        limit = 15 * 60
        first = self.published_batch('t-first', now)

        def pruned(at):
            return self.queue.prune_batches(keep_recent=0, max_age_days=0, now=at, dry_run=True)['pruned_batches']

        self.assertEqual(pruned(now), [])
        self.assertEqual(pruned(now + limit), [])
        self.assertEqual(pruned(now + limit + 1), [first])
        # A newer publication ends the protection at once.
        second = self.published_batch('t-second', now + 10)
        self.assertEqual(pruned(now + 20), [first])
        self.assertEqual(set(pruned(now + 10 + limit + 1)), {first, second})
        # Equal times: the batch ID decides, so exactly one batch stays.
        third = self.published_batch('t-third', now + 10)
        self.assertEqual(set(pruned(now + 20)), {first, min(second, third)})

    def test_sqlite_schema_is_pinned(self):
        tables = [row['name'] for row in self.queue.db.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")]
        schema = {table: ' '.join(row['name'] for row in self.queue.db.execute(f'PRAGMA table_info({table})')) for table in tables}
        self.assertEqual(self.queue.db.execute('PRAGMA user_version').fetchone()[0], module.CURRENT_SCHEMA_VERSION)
        self.assertEqual(schema, {
            'base_health': 'head_sha status checked_at detail',
            'batches': 'id spec status created detail',
            'failure_streaks': 'requester_key base consecutive_failures last_batch_id updated_at',
            'install_lease': 'singleton batch_id installed_at displaced',
            'lease': 'singleton owner pid started',
            'publications': 'task_id commit_id',
            'queue_meta': 'singleton slot_generation',
            'release_slot': 'singleton slot_id generation holder_requester holder_title batch_id reserved_entry_id stage '
                            'acquired_at stage_updated_at expires_at displaced slot_kind participant_requesters_json '
                            'train_id train_leader reclaim_reason restart_paused_at',
            'results': 'identity batch_id',
            'state_times': 'entity updated started finished',
            'task_requesters': 'task_id requester',
            'tasks': 'id fingerprint spec status batch_id created detail commit_message touched_targets_json train_eligible '
                     'skip_count eligible_wait_seconds eligible_since wake_sent_at train_id',
            'train_runs': 'id state base_head_sha verified_head_sha batch_id task_ids_json survivor_task_ids_json '
                          'culprit_task_ids_json conflict_task_ids_json leader_requester leader_pid reclaim_reason deadline_at '
                          'attempts infra_retries split_state_json participant_confirmations_json detail created_at updated_at',
            'waitlist': 'id kind requester requester_key title queued_at attempts status',
        })


class AutonomousSlotTests(unittest.TestCase):
    CHAT = {'claudeSession': 'chat-a'}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.queue = module.VerificationQueue(self.temp.name)
        self.addCleanup(lambda: self.queue.close())

    def build(self, name, requester=None, now=1000):
        """A built batch that awaits its live check and holds the slot, as `run` leaves it."""
        self.queue.submit(dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')], needs_live=True), requester=requester)
        self.assertEqual(self.queue.acquire_slot(requester, name, now=now, stage='building')['state'], 'acquired')
        batch = self.queue.execute_next(lambda *args: 0, caller_requester=requester)
        self.queue.advance_slot_stage(batch['id'], 'awaiting_install', now=now, requester=requester)
        return batch['id']

    def refused(self, state, action, *args, **values):
        with self.assertRaises(module.SlotDisplaced) as caught:
            action(*args, **values)
        self.assertEqual(caught.exception.details['state'], state)

    def test_a_manual_batch_does_not_wait_for_a_staged_build(self):
        batch = self.build('auto')
        self.assertEqual(self.queue.acquire_slot(self.CHAT, 'manual', now=1001, allow_enqueue=False)['state'], 'busy')
        self.assertEqual(self.queue.release_slot_for_batch(batch, reason='awaiting_window', now=1002)['state'], 'released')
        self.assertEqual(self.queue.release_slot_for_batch(batch, now=1003)['state'], 'not_held')
        self.assertEqual(self.queue.batch(batch)['status'], 'awaiting_live')
        manual = self.build('manual', self.CHAT, now=1004)
        # Its slot is never released or taken on behalf of the staged build.
        self.assertEqual(self.queue.release_slot_for_batch(batch, now=1005)['state'], 'not_held')
        self.refused('refused', self.queue.release_slot_for_batch, manual, now=1005)
        self.refused('busy', self.queue.claim_autonomous_restart, batch, now=1006)
        self.assertEqual(self.queue.release_slot(1006)['batch_id'], manual)
        self.queue.complete_slot_for_batch(manual, now=1007)
        claimed = self.queue.claim_autonomous_restart(batch, ttl=900, now=1008)['slot']
        self.assertEqual((claimed['batch_id'], claimed['stage'], claimed['expires_at']), (batch, 'awaiting_restart', 1908))
        self.queue.check_slot_ownership(batch, now=1009)

    def test_an_installed_manual_batch_is_not_overwritten(self):
        batch = self.build('auto')
        self.queue.release_slot_for_batch(batch, now=1001)
        manual = self.build('manual', self.CHAT, now=1002)
        self.queue.record_install_lease(manual, 1003)
        self.queue.release_slot_for_batch(manual, requester=self.CHAT, now=1004)
        self.refused('busy', self.queue.claim_autonomous_restart, batch, now=1005)
        self.assertIsNone(self.queue.release_slot(1005))
        late = 1003 + module.INSTALL_LEASE_LIMIT_SECONDS
        self.assertEqual(self.queue.claim_autonomous_restart(batch, now=late)['state'], 'claimed')

    def test_the_heartbeat_keeps_the_slot_through_the_observation_and_sleep(self):
        batch = self.build('auto')
        self.queue.release_slot_for_batch(batch, now=1001)
        self.refused('free', self.queue.renew_slot, batch, now=1002)
        self.queue.claim_autonomous_restart(batch, now=1010)
        for now in (1010, 1310, 1610):
            self.assertEqual(self.queue.renew_slot(batch, ttl=900, now=now)['slot']['expires_at'], now + 900)
        self.refused('displaced', self.queue.renew_slot, batch, requester=self.CHAT, now=1611)
        self.queue.reconcile_directives({'_app_alive': True, 'lastRestartAt': 1700}, now=1700)
        # The Mac slept past the limit and nobody took the slot.
        self.assertTrue(self.queue.release_slot(9000)['expired'])
        self.assertFalse(self.queue.renew_slot(batch, now=9000)['slot']['expired'])

    def test_publishing_again_claims_the_slot_back(self):
        batch = self.build('auto')
        self.queue.claim_autonomous_restart(batch, now=1010)
        manual = self.build('manual', self.CHAT, now=5000)
        self.assertEqual(self.queue.batch(batch)['status'], 'stale_restart_wait')
        self.refused('displaced', self.queue.renew_slot, batch, now=5001)
        self.refused('busy', self.queue.claim_autonomous_restart, batch, now=5001)
        self.queue.release_slot_for_batch(manual, requester=self.CHAT, now=5002)
        self.assertEqual(self.queue.claim_autonomous_restart(batch, now=5003)['state'], 'claimed')
        self.assertEqual((self.queue.batch(batch)['status'], self.queue.status('auto')['status']), ('awaiting_live', 'awaiting_live'))
        self.queue.check_slot_ownership(batch, now=5004)

    def test_only_the_app_claims_and_only_a_usable_batch(self):
        batch = self.build('auto')
        with self.assertRaises(ValueError):
            self.queue.claim_autonomous_restart(batch, requester=self.CHAT, now=1001)
        with self.assertRaises(KeyError):
            self.queue.claim_autonomous_restart('missing', now=1001)
        self.queue.cancel_batch(batch, now=1002)
        self.refused('unusable', self.queue.claim_autonomous_restart, batch, now=1003)

    def test_every_end_of_an_autonomous_build_frees_the_slot_for_the_next_chat(self):
        for reason in ('drain_expired', 'stale_base', 'watchdog_timed_out', 'watchdogRolledBack', 'quarantine', 'cancel', 'installedUnpublished', 'published'):
            with self.subTest(reason=reason):
                batch = self.build(reason)
                self.queue.claim_autonomous_restart(batch, now=1010)
                entry = self.queue.acquire_slot(self.CHAT, 'next', now=1011)['entry']
                self.assertEqual(self.queue.release_slot_for_batch(batch, reason=reason, now=1012)['next_slot']['reserved_entry_id'], entry['id'])
                self.queue.dequeue_waitlist(requester=self.CHAT, now=1013)
                self.assertIsNone(self.queue.release_slot(1014))

    def test_the_command_line_reports_a_lost_slot_with_its_own_code(self):
        batch = self.build('auto', now=time.time())
        environment = {k: v for k, v in os.environ.items() if k not in dict(module.REQUESTER_ENV)}
        def call(*arguments):
            return subprocess.run([sys.executable, str(Path(__file__).with_name('verify-project.py')), '--state-dir', self.temp.name, *arguments],
                                  env=environment, capture_output=True, text=True, timeout=60)
        released = call('release-slot', batch, '--reason', 'awaiting_window')
        self.assertEqual((released.returncode, json.loads(released.stdout)['state']), (0, 'released'), released.stderr)
        self.assertEqual(call('renew-slot', batch, '--ttl', '900').returncode, 3)
        self.assertEqual(call('claim-autonomous-restart', batch, '--ttl', '900').returncode, 0)
        self.assertEqual(call('renew-slot', batch, '--ttl', '900').returncode, 0)


class FailureCapTests(unittest.TestCase):
    CHAT = {'claudeSession': 'chat-a'}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.queue = module.VerificationQueue(self.temp.name)
        self.addCleanup(lambda: self.queue.close())

    def submit(self, name, requester=None, **values):
        task = dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')])
        task.update(values)
        return self.queue.submit(task, requester=requester)

    def run_task(self, name, code, requester=None, **values):
        self.submit(name, requester, **values)
        return self.queue.execute_next(lambda *args: code, caller_requester=requester)

    def test_third_submit_is_refused_after_a_reopen_and_needs_a_reasoned_override(self):
        self.run_task('a', 1, self.CHAT)
        self.run_task('b', 1, self.CHAT)
        self.queue.close()
        self.queue = module.VerificationQueue(self.temp.name)
        self.assertEqual(self.queue.consecutive_failures(self.CHAT, 'base'), 2)
        for values in ({}, {'override_failure_cap': True}, {'scope_reason': 'fixed'}):
            with self.subTest(values=values), self.assertRaisesRegex(ValueError, 'override-failure-cap'):
                self.submit('c', self.CHAT, **values)
        self.assertIsNone(self.queue.status('c'))
        self.assertEqual(self.submit('a', self.CHAT)['status'], 'failed')  # an existing ID is not a new submission
        self.run_task('c', 1, self.CHAT, override_failure_cap=True, scope_reason='fixed the fixture')
        self.assertEqual(self.queue.consecutive_failures(self.CHAT, 'base'), 3)

    def test_count_is_per_requester_and_base(self):
        self.run_task('a', 1, self.CHAT)
        self.run_task('b', 1, self.CHAT)
        self.submit('other-base', self.CHAT, base='next')
        self.submit('other-chat', {'claudeSession': 'chat-b'})
        self.submit('manual')
        self.assertEqual(self.queue.consecutive_failures(None, 'base'), 0)

    def test_pass_resets_and_other_outcomes_do_not_count(self):
        for name, needs_live, status in (('verified', False, 'verified'), ('live', True, 'awaiting_live')):
            self.run_task(name + '-fail', 1)
            self.assertEqual(self.queue.consecutive_failures(None, 'base'), 1)
            self.assertEqual(self.run_task(name, 0, needs_live=needs_live)['status'], status)
            self.assertEqual(self.queue.consecutive_failures(None, 'base'), 0)
        def crash(*args):
            raise RuntimeError('lost runner')
        self.submit('interrupted')
        with self.assertRaises(RuntimeError):
            self.queue.execute_next(crash)
        def busy(*args):
            raise module.VerificationDeferred('busy')
        self.submit('deferred')
        self.assertEqual(self.queue.execute_next(busy)['status'], 'planned')
        self.assertEqual(self.queue.consecutive_failures(None, 'base'), 0)

    def test_one_failed_batch_counts_once_for_a_requester_with_two_tasks(self):
        self.submit('a', self.CHAT)
        self.submit('b', self.CHAT)
        self.assertEqual(self.queue.execute_next(lambda *args: 1, caller_requester=self.CHAT)['spec']['task_ids'], ['a', 'b'])
        self.assertEqual(self.queue.consecutive_failures(self.CHAT, 'base'), 1)

    def test_metadata_is_validated_and_survives_patch_aliases_in_the_batch(self):
        for values in ({'allow_full_native_tests': 1}, {'override_failure_cap': 'yes'}, {'web_source_root': 'relative'}):
            with self.subTest(values=values), self.assertRaises(ValueError):
                self.submit('bad', **values)
        self.submit('a', patch_digest='same')
        self.submit('alias', patch_digest='same', scope_reason='all suites', allow_full_native_tests=True, web_source_root='/wt')
        batch = self.queue.plan_batch()['spec']
        self.assertEqual([t['id'] for t in batch['tasks']], ['a'])
        self.assertEqual((batch['scope_reason'], batch['allow_full_native_tests'], batch['web_source_roots']), ('all suites', True, ['/wt']))


class SchemaVersionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

    def dump(self):
        with contextlib.closing(sqlite3.connect(Path(self.temp.name) / 'queue.sqlite3')) as db:
            return db.execute('PRAGMA user_version').fetchone()[0], list(db.iterdump())

    def test_v2_data_survives_the_migration_which_runs_once(self):
        queue = module.VerificationQueue(self.temp.name)
        queue.submit(dict(id='old', base='base', snapshot_id='s', checks=[dict(kind='build')], needs_live=True), requester={'claudeSession': 'a'})
        queue.acquire_slot({'claudeSession': 'a'}, 'Old', now=1000)
        # Back to the v2 schema.
        for table, columns in module._V3_COLUMNS.items():
            for name, _ in columns:
                queue.db.execute(f'ALTER TABLE {table} DROP COLUMN {name}')
        for table in ('train_runs', 'base_health'):
            queue.db.execute(f'DROP TABLE {table}')
        queue.db.execute('PRAGMA user_version = 2')
        queue.close()
        for _ in range(2):
            queue = module.VerificationQueue(self.temp.name)
            task, slot = queue.projection(now=1001)['tasks'][0], queue.release_slot(1001)
            queue.close()
            self.assertEqual((task['id'], task['status'], task['train_eligible'], task['skip_count'], task['touched_targets']), ('old', 'queued', False, 0, []))
            self.assertEqual((slot['holder_title'], slot['slot_kind'], slot['participant_requesters']), ('Old', 'solo', None))
        self.assertEqual(self.dump()[0], 3)

    def test_an_older_script_refuses_a_newer_database_without_a_change(self):
        module.VerificationQueue(self.temp.name).close()
        before = self.dump()
        with patch.object(module, 'CURRENT_SCHEMA_VERSION', 2), self.assertRaisesRegex(RuntimeError, r'version 3 is newer .* \(2\)'):
            module.VerificationQueue(self.temp.name)
        self.assertEqual(self.dump(), before)


class TrainStoreTests(unittest.TestCase):
    """The rules of trains that need no Git and no checks."""
    A, B, C = ({'claudeSession': name} for name in 'abc')

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.queue = module.VerificationQueue(self.temp.name)
        self.addCleanup(self.queue.close)
        self.t = time.time()

    def task(self, name, requester=None, eligible=True, **values):
        spec = dict(id=name, base='base', snapshot_id=name, checks=[dict(kind='build')], needs_live=True, commit_message='Do ' + name,
                    touched_targets=['App'], train_eligible=eligible)
        return self.queue.submit({**spec, **values}, requester=requester)

    def train(self, *names, requester=None, pid=None, at=0):
        answer = self.queue.open_train(requester or self.A, pid, 'head', list(names), now=self.t + at)
        self.assertEqual(answer['state'], 'acquired')
        return answer['train']['id']

    def passed(self, *names, **values):
        train_id = self.train(*names, **values)
        batch = self.queue.start_train_batch(train_id, 'head', list(names), {}, now=self.t)
        self.queue.pass_train_batch(train_id, batch['id'], 'head', now=self.t)
        return train_id, batch['id']

    def test_train_metadata_is_validated_and_is_not_part_of_the_input(self):
        first = self.task('a', self.A)
        self.assertEqual((first['commit_message'], first['touched_targets'], first['train_eligible']), ('Do a', ['App'], True))
        self.assertNotIn('commit_message', first['spec'])
        self.assertEqual(self.task('a', self.A, commit_message='Better')['commit_message'], 'Better')
        for values in ({'commit_message': ' '}, {'commit_message': None}, {'needs_live': False}, {'touched_targets': 'App'},
                       {'train_eligible': 1}, {'commit_message': 'x\n\nCo-Authored-By: y'}):
            with self.subTest(values=values), self.assertRaises(ValueError):
                self.task('bad', **values)

    def test_a_solo_run_leaves_train_tasks_alone(self):
        self.task('rides', self.A)
        self.task('solo', self.A, eligible=False)
        self.assertEqual(self.queue.plan_batch(caller_requester=self.A)['spec']['task_ids'], ['solo'])

    def test_every_participant_owns_the_slot_and_only_the_leader_releases_it(self):
        self.task('a', self.A), self.task('b', self.B), self.task('c', self.C)
        self.queue.acquire_slot(self.A, 'a', now=self.t)
        self.queue.enqueue_waitlist(self.B, 'b', now=self.t)
        _, batch = self.passed('a', 'b')
        slot = self.queue.release_slot(self.t)
        self.assertEqual((slot['slot_kind'], slot['participant_requesters'], slot['train_leader'], slot['batch_id']), ('train', [self.A, self.B], self.A, batch))
        self.assertEqual(self.queue.waitlist(), [])
        for requester in (self.A, self.B):
            self.assertEqual(self.queue.check_slot_ownership(batch, requester=requester, now=self.t)['batch_id'], batch)
        for refused in (lambda: self.queue.check_slot_ownership(batch, requester=self.C, now=self.t),
                        lambda: self.queue.release_slot_cmd(requester=self.B, now=self.t),
                        lambda: self.queue.release_slot_for_batch(batch, requester=self.B, now=self.t)):
            self.assertRaises(module.SlotDisplaced, refused)
        # A participant that verifies something else waits like any other chat.
        self.assertEqual(self.queue.acquire_slot(self.B, 'other', now=self.t)['state'], 'queued')
        # A busy participant protects the slot of an idle leader.
        app = {'_observer_active': True, 'busyChatRequesters': [self.B]}
        self.assertIsNone(self.queue.reclaim_reason(slot, self.t, app, claim_expired=True))
        self.assertEqual(self.queue.reclaim_reason(slot, self.t, {**app, 'busyChatRequesters': []}, claim_expired=True), 'orphaned')

    def test_waiting_counts_only_outside_other_trains(self):
        self.task('a', self.A), self.task('b', self.B)
        self.queue.db.execute('UPDATE tasks SET eligible_since=?', (self.t - 100,))
        train_id = self.train('a')
        waited = lambda at: self.queue.eligible_wait(self.queue.status('b'), self.t + at)
        self.assertEqual((waited(0), waited(5000)), (100, 100))
        self.task('late', self.C)
        self.assertIsNone(self.queue.status('late')['eligible_since'])
        self.queue.end_train(train_id, 'failed', 'done', now=self.t + 5000)
        self.assertEqual((waited(5000), waited(5010)), (100, 110))
        self.assertEqual(self.queue.status('late')['eligible_since'], self.t + 5000)

    def test_conflict_and_stale_ask_for_one_wake_up_and_never_touch_the_cap(self):
        for name in 'abc':
            self.task(name, self.A)
        for turn in range(3):
            self.queue.settle_boarding(['a'], ['b'], [], 'head', now=self.t + turn)
        self.queue.settle_boarding([], [], ['c'], 'head', now=self.t + 5)
        rows = [self.queue.status(n) for n in 'abc']
        self.assertEqual([r['status'] for r in rows], ['conflict', 'stale', 'stale'])
        self.assertEqual([r['wake_sent_at'] for r in rows], [self.t, self.t + 2, self.t + 5])
        self.assertEqual(rows[1]['skip_count'], 3)
        self.assertEqual(self.queue.consecutive_failures(self.A, 'base'), 0)

    def test_a_set_aside_task_returns_only_after_the_train_ends(self):
        for name, requester in zip('abc', (self.A, self.B, self.C)):
            self.task(name, requester)
        train_id = self.train('a', 'b', 'c')
        batch = self.queue.start_train_batch(train_id, 'head', ['a', 'b', 'c'], {})
        self.queue.fail_train_batch(train_id, batch['id'], {}, 'build returned 1')
        self.assertEqual(self.queue.settle_isolation(train_id, ['a'], ['b'], {}, 'build returned 1'), ['c'])
        self.assertEqual([self.queue.consecutive_failures(r, 'base') for r in (self.A, self.B, self.C)], [1, 0, 0])
        batch = self.queue.start_train_batch(train_id, 'head', ['c'], {})
        self.queue.pass_train_batch(train_id, batch['id'], 'head')
        self.queue.transition('c', 'verified')
        self.assertEqual((self.queue.train(train_id)['state'], self.queue.status('b')['status']), ('verified', 'batch_conflict'))
        self.assertIsNone(self.queue.status('b')['wake_sent_at'])
        self.queue.transition('c', 'published', commit='c' * 40)
        back = self.queue.status('b')
        self.assertEqual((self.queue.train(train_id)['state'], back['status'], back['skip_count'], back['train_id']), ('published', 'queued', 1, None))
        self.assertEqual(self.queue.train_candidates()[0]['id'], 'b')

    def test_every_end_of_the_batch_ends_the_train(self):
        ends = {'failed': lambda b: self.queue.transition(b, 'blocked', 'live check failed'),
                'cancelled': lambda b: self.queue.cancel_batch(self.queue.status(b)['batch_id']),
                'reverted': lambda b: self.queue.reconcile_directives({'rolledBackBatches': [{'batch_id': self.queue.status(b)['batch_id']}]})}
        for state, end in ends.items():
            with self.subTest(state=state):
                self.task(state, self.A)
                train_id, batch = self.passed(state)
                end(state)
                self.queue.complete_slot_for_batch(batch)
                self.assertEqual(self.queue.train(train_id)['state'], state)
        self.assertIsNone(self.queue.active_train())

    def orphan(self, name, **values):
        """A train that waits for its installation without the slot."""
        self.task(name, self.A)
        train_id, batch = self.passed(name, **values)
        self.queue.release_slot_for_batch(batch, requester=self.A, now=self.t)
        return train_id, batch

    def cancel_orphans(self, *trains, batches=(), at=1, now=2):
        self.queue.reconcile_directives({
            'cancelledOrphanTrains': ['junk', {'train_id': 7}, {'train_id': 'unknown', 'at': self.t},
                                      *({'train_id': t, 'reason': 'no_owner', 'at': self.t + at} for t in trains)],
            'cancelledOrphanBatches': ['junk', {'batch_id': 'unknown'}, *({'batch_id': b, 'reason': 'no_owner', 'at': self.t + at} for b in batches)],
        }, now=self.t + now)

    def test_the_app_cancels_an_orphaned_train_and_its_tasks(self):
        train_id, batch = self.orphan('a')
        self.cancel_orphans(train_id)
        train = self.queue.train(train_id)
        self.assertEqual((train['state'], train['detail']), ('cancelled', 'Orphaned: no_owner'))
        self.assertEqual((self.queue.batch(batch)['status'], self.queue.status('a')['status']), ('cancelled', 'cancelled'))
        self.assertIsNone(self.queue.active_train())
        # The app repeats the directive until it sees the result.
        self.cancel_orphans(train_id, now=9)
        self.assertEqual(self.queue.train(train_id), train)

    def test_an_orphaned_train_without_a_result_leaves_no_running_task(self):
        self.task('a', self.A)
        train_id = self.train('a', pid=4242)
        batch = self.queue.start_train_batch(train_id, 'head', ['a'], {}, now=self.t)
        self.queue.db.execute('DELETE FROM release_slot')
        with patch.object(module, 'pid_is_alive', return_value=True):
            self.cancel_orphans(train_id)
        self.assertEqual(self.queue.train(train_id)['state'], 'running')
        with patch.object(module, 'pid_is_alive', return_value=False):
            self.cancel_orphans(train_id)
        self.assertEqual((self.queue.train(train_id)['state'], self.queue.batch(batch['id'])['status'], self.queue.status('a')['status']),
                         ('cancelled', 'interrupted', 'cancelled'))

    def test_a_train_that_somebody_took_up_again_is_not_cancelled(self):
        train_id, batch = self.orphan('a')
        self.cancel_orphans(train_id, at=-1)
        self.queue.record_install_lease(batch, self.t)
        self.assertEqual(json.loads((self.queue.root / 'status.json').read_text())['install_lease']['batch_id'], batch)
        self.cancel_orphans(train_id, batches=[batch])
        self.queue.restore_install_lease(None)
        self.queue.claim_autonomous_restart(batch, now=self.t)
        self.cancel_orphans(train_id, batches=[batch])
        self.assertEqual((self.queue.train(train_id)['state'], self.queue.status('a')['status']), ('awaiting_install', 'awaiting_live'))

    def test_the_app_cancels_an_orphaned_batch_without_a_train(self):
        self.task('a', self.A, eligible=False)
        batch = self.queue.execute_next(lambda *args: 0, caller_requester=self.A)['id']
        self.assertEqual(self.queue.batch(batch)['status'], 'awaiting_live')
        self.queue.acquire_slot(self.A, 'a', now=self.t, stage='awaiting_install', batch_id=batch)
        self.cancel_orphans(batches=[batch])
        self.assertEqual(self.queue.batch(batch)['status'], 'awaiting_live')
        self.queue.db.execute('DELETE FROM release_slot')
        self.cancel_orphans(batches=[batch])
        self.assertEqual((self.queue.batch(batch)['status'], self.queue.status('a')['status']), ('cancelled', 'cancelled'))
        self.assertEqual(self.queue.batch(batch)['detail'], 'Orphaned: no_owner')

    def test_a_staged_train_of_the_pool_outlives_the_wait_and_a_docs_only_commit(self):
        train_id, batch = self.orphan('autonomy-1a2b3c4d-entry')
        for hours in (2.5, 25, 72):
            with patch.object(self.queue, '_repository_head', return_value='docs-only'):
                self.queue.reconcile_directives({'cancelledOrphanTrains': []}, now=self.t + hours * 3600)
                self.queue.reconcile_directives(None, now=self.t + hours * 3600)
            self.assertEqual((self.queue.train(train_id)['state'], self.queue.batch(batch)['status']), ('awaiting_install', 'awaiting_live'), hours)

    def test_the_backstop_ends_only_a_day_old_train_that_nobody_holds(self):
        train_id, batch = self.orphan('a')
        day = module.ORPHAN_TRAIN_BACKSTOP_SECONDS
        def state(age=day + 1, head='next', alive=False):
            with patch.object(self.queue, '_repository_head', return_value=head), patch.object(module, 'pid_is_alive', return_value=alive):
                self.queue.reconcile_directives(None, now=self.t + age)
            return self.queue.train(train_id)['state']
        kept = 'awaiting_install'
        self.assertEqual([state(age=day), state(head='head'), state(head=None), state(alive=True)], [kept] * 4)
        self.queue.record_install_lease('another', self.t)
        self.assertEqual(state(), kept)
        self.queue.restore_install_lease(None)
        self.queue.acquire_slot(self.B, 'b', now=self.t + day)
        self.assertEqual(state(), kept)
        self.queue.release_slot_cmd(requester=self.B, now=self.t + day)
        self.assertEqual(state(), 'cancelled')
        self.assertEqual((self.queue.batch(batch)['status'], self.queue.status('a')['status']), ('cancelled', 'cancelled'))

    def test_the_head_is_that_of_the_checkout_around_the_queue(self):
        self.assertIsNone(self.queue._repository_head())
        git = lambda *args: subprocess.run(['git', '-C', self.temp.name, '-c', 'user.name=T', '-c', 'user.email=t@localhost', *args],
                                           check=True, capture_output=True, text=True).stdout.strip()
        git('init', '-q')
        git('commit', '-q', '--allow-empty', '--no-gpg-sign', '-m', 'one')
        self.assertEqual(self.queue._repository_head(), git('rev-parse', 'HEAD'))

    def test_the_app_claims_and_renews_the_slot_of_a_train(self):
        self.task('a', self.A), self.task('b', self.B)
        train_id, batch = self.passed('a', 'b')
        self.queue.release_slot_for_batch(batch, requester=self.A, now=self.t)
        self.queue.claim_autonomous_restart(batch, now=self.t)
        slot = self.queue.release_slot(self.t)
        self.assertEqual((slot['holder_requester'], slot['slot_kind'], slot['train_id']), (None, 'train', train_id))
        self.assertEqual(self.queue.renew_slot(batch, now=self.t)['state'], 'renewed')

    def test_a_killed_leader_leaves_a_train_that_continues(self):
        self.task('a', self.A), self.task('b', self.B)
        train_id = self.train('a', 'b', pid=4242)
        batch = self.queue.start_train_batch(train_id, 'head', ['a', 'b'], {})
        self.queue.recover()
        self.assertEqual([self.queue.status(n)['status'] for n in 'ab'], ['queued', 'queued'])
        self.assertEqual((self.queue.batch(batch['id'])['status'], self.queue.train(train_id)['state']), ('interrupted', 'running'))
        self.assertEqual(self.queue.release_slot()['stage'], 'preparing')
        resume = lambda alive: self.queue.resume_train(train_id, self.B, 4343, pid_alive=lambda pid: alive)
        self.assertEqual(resume(True)['state'], 'train_active')
        train = resume(False)['train']
        self.assertEqual((train['leader_requester'], train['leader_pid'], train['reclaim_reason']), (self.B, 4343, 'leader_dead'))
        self.assertEqual(self.queue.release_slot()['train_leader'], self.B)

    def test_a_leader_is_replaced_only_when_it_is_gone(self):
        self.task('a', self.A), self.task('b', self.B)
        train_id = self.train('a', 'b', pid=4242)
        reclaim = lambda requester, alive=False, **values: self.queue.reclaim_train_leader(train_id, requester, 'lost', pid_alive=lambda pid: alive, **values)
        for refused in (lambda: reclaim(self.B, alive=True), lambda: reclaim(self.C)):
            self.assertRaises(module.SlotDisplaced, refused)
        self.assertEqual(reclaim(None, alive=True)['leader_requester'], None)
        train = reclaim(self.B)
        self.assertEqual((train['leader_requester'], train['reclaim_reason']), (self.B, 'lost'))
        self.assertEqual((self.queue.release_slot()['train_leader'], self.queue.release_slot()['reclaim_reason']), (self.B, 'lost'))
        batch = self.queue.start_train_batch(train_id, 'head', ['a', 'b'], {})
        self.queue.pass_train_batch(train_id, batch['id'], 'head')
        # No process leads a train that waits for its installation, so the app has to confirm that the chat is idle.
        self.assertRaises(module.SlotDisplaced, reclaim, self.A)
        self.assertRaises(module.SlotDisplaced, reclaim, self.A, directives={'_app_alive': True, 'busyChatRequesters': [self.B]})
        self.assertEqual(reclaim(self.A, directives={'_app_alive': True, 'busyChatRequesters': []})['leader_requester'], self.A)

    def test_participants_confirm_one_by_one_or_the_leader_for_all(self):
        self.task('a', self.A), self.task('b', self.B)
        train_id, batch = self.passed('a', 'b')
        self.queue.record_install_lease(batch, self.t)
        confirm = lambda requester, at=1, **values: self.queue.confirm_participant(train_id, requester, {'checks': ['ok']}, now=self.t + at, **values)
        self.assertRaises(ValueError, confirm, self.B, everyone=True)
        self.assertEqual(confirm(self.A), [self.B])
        self.assertEqual(confirm(self.A, everyone=True), [])
        # After the hold of the installed build ran out the leader no longer waits.
        self.assertEqual(confirm(self.A, at=module.INSTALL_LEASE_LIMIT_SECONDS), [])
        self.assertEqual(confirm(self.B), [])
        self.assertEqual(self.queue.train(train_id)['participant_confirmations'][module.canonical(self.B)]['checks'], ['ok'])

    def test_a_train_is_marked_only_with_states_that_need_no_evidence(self):
        self.task('a', self.A), self.task('b', self.B)
        train_id, batch = self.passed('a', 'b')
        for state in ('published', 'verified', 'awaiting_install'):
            self.assertRaises(ValueError, self.queue.mark_train_state, train_id, state)
        self.assertRaises(module.SlotDisplaced, self.queue.mark_train_state, train_id, 'cancelled', requester=self.C)
        train = self.queue.mark_train_state(train_id, 'recombining', requester=self.B)
        self.assertEqual((train['state'], train['verified_head_sha'], self.queue.batch(batch)['status']), ('recombining', None, 'conflict'))
        self.queue.mark_train_state(train_id, 'cancelled', 'not needed')
        self.assertEqual([self.queue.status(n)['status'] for n in 'ab'], ['cancelled', 'cancelled'])
        self.assertIsNone(self.queue.release_slot())

    def test_projection_adds_the_train_and_the_health_of_the_base(self):
        self.task('a', self.A)
        train_id = self.train('a')
        self.queue.record_base_health('head', 'healthy')
        status = json.loads((self.queue.root / 'status.json').read_text())
        self.assertEqual((status['schemaVersion'], status['active_train']['id'], status['train_runs'][0]['task_ids']), (1, train_id, ['a']))
        self.assertEqual(status['base_health']['status'], 'healthy')
        self.assertNotIn('split_state', status['active_train'])
        self.assertEqual((status['tasks'][0]['train_id'], status['tasks'][0]['commit_message']), (train_id, 'Do a'))

    def test_the_second_counted_pause_escalates(self):
        self.task('a', self.A)
        train_id = self.train('a')
        def pause(**values):
            self.queue.start_train_batch(train_id, 'head', ['a'], {})
            train = self.queue.pause_train(train_id, 'disk full', **values)
            return train['state'], train['infra_retries'], self.queue.status('a')['status']
        self.assertEqual(pause(counted=False), ('infra_requeue', 0, 'queued'))
        self.assertEqual(pause(), ('infra_requeue', 1, 'queued'))
        self.assertEqual(pause(counted=False), ('infra_requeue', 1, 'queued'))
        self.assertEqual(pause(), ('escalated', 1, 'escalated'))
        self.assertIn('failed 2 times', self.queue.train(train_id)['detail'])
        self.assertIsNone(self.queue.release_slot())
        self.assertEqual(self.queue.consecutive_failures(self.A, 'base'), 0)

    def test_submitting_a_waiting_task_again_does_not_start_its_clock(self):
        self.task('a', self.A), self.task('b', self.B)
        since = self.queue.status('b')['eligible_since']
        self.assertEqual(self.task('b', self.B)['eligible_since'], since)
        train_id = self.train('a')
        self.assertIsNone(self.task('b', self.B)['eligible_since'])
        self.queue.end_train(train_id, 'failed', 'done', now=self.t + 50)
        self.assertEqual(self.task('b', self.B)['eligible_since'], self.t + 50)


if __name__ == '__main__':
    unittest.main()
