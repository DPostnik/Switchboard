#!/usr/bin/env python3
"""Tests of the host limits and locks: ChatDirectoryRuntime/host_resources.py and host_locks.py.

The expected numbers are those of Tests/AppCoreTests/HostResourceConfigTests.swift, so both sides keep the same formulas.
"""
import contextlib
import fcntl
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
RUNTIME = Path(__file__).resolve().parent.parent / 'ChatDirectoryRuntime'
SWIFT = RUNTIME.parent / 'Sources/AppCore/HostResourceConfig.swift'
spec = importlib.util.spec_from_file_location('host_locks', RUNTIME / 'host_locks.py')
host_locks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(host_locks)
host_resources = host_locks.host_resources
Hardware = host_resources.HardwareProfile
LOW, MEDIUM, HIGH, STUDIO = Hardware(16, 8), Hardware(32, 10), Hardware(64, 16), Hardware(64, 18)
NUMBERS = ('maxConcurrentAutonomousWorkers', 'backlogGroomingConcurrency', 'maxHeavyJobs', 'buildJobsPerTask', 'fullAppBuildSlotWeight',
           'maxBatchSize', 'trainDebounceSeconds', 'maxPendingBranchReady', 'minFreeDiskGB', 'slotWaitTimeoutSeconds', 'buildTimeoutSeconds',
           'maxVerifySlots', 'maxConcurrentReviews', 'maxWarmWorktreeSlots')
BUILD_KEYS = (host_resources.BUILD_TOKEN_KEY, host_resources.BUILD_JOBS_KEY, host_locks.HELD_LOCKS_KEY, host_locks.LEGACY_KEY)


def numbers(config):
    return [config[name] for name in NUMBERS]


def clean_environment(**extra):
    return {**{key: value for key, value in os.environ.items() if key not in BUILD_KEYS}, **extra}


class CachesTestCase(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(os.path.realpath(directory.name))
        self.caches = self.home / 'Library/Caches/Switchboard'
        self.locks = self.caches / 'locks'
        self.locks.mkdir(parents=True)
        self.config = self.caches / 'host-resources.json'


class LimitTests(unittest.TestCase):
    def test_tier_follows_memory_and_cores(self):
        tiers = [Hardware(*profile).tier.name for profile in [(23, 20), (24, 8), (47, 20), (48, 11), (48, 12), (64, 16)]]
        self.assertEqual(tiers, ['low', 'medium', 'medium', 'medium', 'high', 'high'])

    def test_each_tier_has_its_defaults_and_ceilings(self):
        defaults = host_resources.default_config
        self.assertEqual(numbers(defaults(LOW)), [2, 2, 1, 0, 1, 2, 15, 2, 20, 600, 1200, 1, 1, 1])
        self.assertEqual(numbers(defaults(MEDIUM)), [4, 2, 2, 0, 2, 3, 15, 4, 25, 600, 1200, 1, 2, 2])
        for hardware in (HIGH, STUDIO):
            self.assertEqual(numbers(defaults(hardware)), [6, 3, 3, 0, 2, 4, 15, 6, 30, 600, 1200, 2, 3, 4])
            self.assertEqual(numbers(defaults(hardware, 'mac-studio-local-llm')), [5, 2, 2, 6, 2, 4, 15, 6, 30, 600, 1200, 2, 3, 4])
        self.assertEqual(numbers(defaults(LOW, 'mac-studio-local-llm')), [4, 2, 2, 4, 2, 4, 15, 2, 20, 600, 1200, 1, 1, 1])
        self.assertEqual(defaults(HIGH)['liveCpuBusyFactor'], 0.75)
        tiers = [host_resources.LOW, host_resources.MEDIUM, host_resources.HIGH]
        self.assertEqual([(tier.max_workers, tier.max_grooming, tier.max_verify_slots, tier.max_concurrent_reviews, tier.max_warm_worktree_slots) for tier in tiers],
                         [(4, 3, 1, 2, 2), (8, 4, 2, 4, 4), (12, 6, 4, 6, 6)])
        self.assertEqual([tier.max_heavy(16) for tier in tiers] + [tiers[2].max_heavy(8)], [2, 4, 6, 4])
        self.assertEqual([tier.max_total_threads(16) for tier in tiers], [16, 18, 18])

    def test_every_field_is_clamped(self):
        def clamped(value, factor):
            return host_resources.clamp_config({**host_resources.default_config(HIGH), **dict.fromkeys(NUMBERS, value), 'liveCpuBusyFactor': factor}, HIGH)
        self.assertEqual(numbers(clamped(100_000, 7)), [12, 6, 6, 3, 6, 6, 120, 12, 100, 1800, 3600, 4, 6, 6])
        self.assertEqual(numbers(clamped(-5, 0)), [1, 1, 1, 0, 1, 1, 0, 1, 10, 60, 120, 1, 1, 1])
        self.assertEqual([clamped(1, factor)['liveCpuBusyFactor'] for factor in (7, 0, float('nan'), float('inf'))], [0.95, 0.50, 0.75, 0.75])

    def test_compiler_jobs_stay_in_the_share_of_their_slots(self):
        config = host_resources.default_config(HIGH)
        def jobs(hardware=HIGH, weight=1, override=None):
            return host_resources.effective_build_jobs(config, weight, hardware, override)
        self.assertEqual([host_resources.effective_weight(config, weight) for weight in (-1, 0, 1, 2, 9)], [1, 1, 1, 2, 3])
        self.assertEqual([jobs(weight=weight) for weight in (1, 2, 3, 9)], [5, 10, 15, 15])
        config['buildJobsPerTask'] = 6
        self.assertEqual([jobs(weight=weight) for weight in (1, 2, 3)], [6, 12, 16])
        self.assertEqual([jobs(override=override) for override in (None, 0, -3, 2, 64)], [6, 6, 6, 2, 6])
        self.assertEqual(jobs(weight=2, override=64), 12)
        config = host_resources.default_config(LOW)
        self.assertEqual(jobs(LOW), 8)
        self.assertEqual([host_resources.build_jobs_override({'SWITCHBOARD_BUILD_JOBS': value}) for value in ('4', 'x', '')] + [host_resources.build_jobs_override({})],
                         [4, None, None, None])

    def test_field_names_are_those_of_the_swift_struct(self):
        body = SWIFT.read_text().split('public struct HostResourceConfig')[1].split('private init')[0]
        self.assertEqual(set(re.findall(r'^    public var (\w+)', body, re.M)) - {'updatedAt', 'updatedBy'}, set(host_resources.default_config(HIGH)))
        # Agents may write to the cache folder, so the pauses around a restart are stored by the app alone.
        self.assertFalse({'backlogCooldown', 'postRestartSoak'} & (set(host_resources.FIELDS) | set(re.findall(r'\w+', body))))


class FileTests(CachesTestCase):
    def read(self, content=None):
        if content is not None:
            self.config.write_bytes(content.encode())
        return host_resources.read_file(self.config, HIGH)

    def test_a_file_is_read_back_clamped_and_private(self):
        self.assertEqual(self.read(), ('missing', None))
        host_resources.write_file({**host_resources.default_config(HIGH), 'maxHeavyJobs': 99}, self.caches, HIGH, 'test')
        state, config = self.read()
        self.assertEqual((state, config['maxHeavyJobs'], config['updatedBy']), ('loaded', 6, 'test'))
        self.assertRegex(config['updatedAt'], r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$')
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o600)
        self.assertEqual(sorted(path.name for path in self.caches.iterdir()), ['host-resources.json', 'host-resources.write.lock', 'locks'])

    def test_absent_and_null_fields_come_from_the_profile(self):
        _, config = self.read('{"schemaVersion":1,"profile":"mac-studio-local-llm","maxHeavyJobs":1,"maxBatchSize":null,"other":[1]}')
        self.assertEqual([config[name] for name in ('maxHeavyJobs', 'fullAppBuildSlotWeight', 'maxConcurrentAutonomousWorkers', 'maxBatchSize')], [1, 1, 5, 4])
        self.assertEqual(self.read('{"maxHeavyJobs":2.0,"liveCpuBusyFactor":0.6}')[1]['maxHeavyJobs'], 2)

    def test_only_a_small_regular_file_of_this_schema_counts(self):
        valid = '{"schemaVersion":1,"profile":"auto"}'
        self.assertEqual(self.read(valid + ' ' * (8192 - len(valid)))[0], 'loaded')
        for content in ('', valid + ' ' * (8193 - len(valid)), '{', '[]', '[' * 8000, '{"schemaVersion":2}', '{"schemaVersion":1,"profile":"other"}',
                        '{"profile":1}', '{"maxHeavyJobs":"3"}', '{"maxHeavyJobs":true}', '{"maxHeavyJobs":1.5}', '{"maxHeavyJobs":1' + '0' * 400 + '}',
                        '{"liveCpuBusyFactor":NaN}', '{"updatedBy":1}'):
            self.assertEqual(self.read(content)[0], 'invalid', content[:60])
        target = self.caches / 'target.json'
        target.write_text(valid)
        for make in (lambda: self.config.symlink_to(target), lambda: os.mkfifo(self.config), self.config.mkdir):
            self.config.unlink()
            make()
            self.assertEqual(self.read()[0], 'invalid')
            if self.config.is_dir():
                self.config.rmdir()
                self.config.touch()

    def test_without_a_file_the_slots_in_use_make_the_defaults_careful(self):
        for damage in (None, '{'):
            if damage:
                self.config.write_text(damage)
            self.assertEqual([host_resources.load_config(self.caches, hardware)['maxHeavyJobs'] for hardware in (LOW, MEDIUM, STUDIO)], [1, 2, 2])
        self.locks.rmdir()
        self.assertEqual(host_resources.load_config(self.caches, STUDIO)['maxHeavyJobs'], 3)

    def cli(self, *arguments, script='host_resources.py'):
        return subprocess.run(['/usr/bin/python3', '-I', '-B', str(RUNTIME / script), *arguments], capture_output=True, text=True,
                              env=clean_environment(HOME=str(self.home)))

    def test_command_line(self):
        def run(*arguments):
            result = self.cli(*arguments, '--json')
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        self.assertEqual(run('show')['source'], 'conservative')
        self.assertFalse(self.config.exists())
        self.assertEqual(run('set', '--max-batch-size', '6', '--min-free-disk-gb', '11')['config']['maxBatchSize'], 6)
        config = run('set', '--max-heavy-jobs', '1')['config']
        self.assertEqual((config['maxBatchSize'], config['minFreeDiskGB'], config['maxHeavyJobs'], config['updatedBy']), (6, 11, 1, 'cli'))
        # A profile starts again from its own defaults; flags of the same call come on top.
        config = run('set', '--profile', 'mac-studio-local-llm', '--backlog-grooming-concurrency', '1')['config']
        self.assertEqual((config['profile'], config['maxBatchSize'], config['maxHeavyJobs'], config['backlogGroomingConcurrency']), ('mac-studio-local-llm', 4, 2, 1))
        self.assertEqual(host_resources.read_file(self.config, Hardware.current()), ('loaded', config))
        before = self.config.read_bytes()
        for arguments in (['set', '--profile', 'other'], ['set'], ['set', '--max-heavy-jobs', 'x'], ['remove']):
            self.assertNotEqual(self.cli(*arguments).returncode, 0, arguments)
        self.assertEqual(self.config.read_bytes(), before)
        config = run('reset')['config']
        self.assertEqual(numbers(config), numbers(host_resources.default_config(Hardware.current())))
        self.assertIn('maxHeavyJobs: ', self.cli('show').stdout)
        self.assertEqual(self.cli('--help', script='host_locks.py').returncode, 0)
        self.assertEqual(host_resources.cli_path(), str(RUNTIME / 'host_resources.py'))
        self.assertEqual(list(RUNTIME.rglob('host_*.pyc')), [])


class ProbeTests(CachesTestCase):
    def test_the_probe_counts_held_slots_and_takes_none(self):
        texts = {'heavy-slot-0.lock': '{"token":"a","pid":7,"boot_time":5}', 'heavy-slot-1.lock': 'no json',
                 'heavy-slot-2.lock': '{"token":"b"}', 'checkout-x.lock': '{"token":"c"}'}
        files = {}
        for name, text in texts.items():
            (self.locks / name).write_text(text)
            files[name] = (self.locks / name).open('r+')
            self.addCleanup(files[name].close)
            if name != 'heavy-slot-2.lock':
                fcntl.flock(files[name], fcntl.LOCK_EX | fcntl.LOCK_NB)
        os.mkfifo(self.locks / 'heavy-slot-3.lock')
        (self.locks / 'heavy-slot-4.lock').symlink_to(self.locks / 'heavy-slot-0.lock')
        with patch.object(host_resources.fcntl, 'flock', wraps=fcntl.flock) as flock:
            probe = host_resources.probe_heavy_slots(self.locks)
        self.assertEqual({call.args[1] for call in flock.call_args_list}, {fcntl.LOCK_SH | fcntl.LOCK_NB})
        self.assertEqual((probe.occupied, probe.active_tokens, probe.holder_pids), (2, {'a'}, {7}))
        fcntl.flock(files['heavy-slot-2.lock'], fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.assertEqual(host_resources.probe_heavy_slots(self.home / 'missing').occupied, 0)

    def test_only_an_exclusive_legacy_lock_is_reported(self):
        self.assertFalse(host_resources.probe_legacy_build_lock_exclusive(self.caches))
        with (self.caches / 'build.lock').open('a') as lock:
            for operation, expected in [(fcntl.LOCK_SH, False), (fcntl.LOCK_EX, True)]:
                fcntl.flock(lock, operation)
                self.assertEqual(host_resources.probe_legacy_build_lock_exclusive(self.caches), expected)

    def test_live_state_can_be_read(self):
        self.assertIn(host_resources.current_memory_pressure(), ('normal', 'warn', 'critical'))
        with patch.object(host_resources, 'sysctl_integer', return_value=None):
            self.assertEqual(host_resources.current_memory_pressure(), 'unknown')
        self.assertGreater(host_resources.free_disk_gb(self.caches / 'not/there'), 0)
        self.assertLess(host_resources.boot_time_seconds(), time.time())
        me = host_resources.process(os.getpid())
        self.assertEqual((me.parent, me.group), (os.getppid(), os.getpgrp()))
        self.assertLess(abs(me.started - time.time()), 3600)


# Runs `host_locks.run_locked` on a Mac of a given size: script, options, command.
DRIVER = '''
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location('host_locks', sys.argv[1])
host_locks = importlib.util.module_from_spec(spec); spec.loader.exec_module(host_locks)
options = json.loads(sys.argv[2])
hardware, free = options.pop('hardware'), options.pop('free')
host_locks.STOP_GRACE = 0.3
host_locks.host_resources.HardwareProfile.current = classmethod(lambda cls: cls(*hardware))
host_locks.host_resources.free_disk_gb = lambda path=None: free
sys.exit(host_locks.run_locked(sys.argv[3:], **options))
'''
# Says that it runs, and with which token; ends when `<name>.go` appears.
JOB = '''
import os, sys, time
folder, name = sys.argv[1:]
with open(folder + '/log', 'a') as log: log.write(name + ' ' + os.environ['SWITCHBOARD_BUILD_TOKEN'] + '\\n')
end = time.monotonic() + 60
while not os.path.exists(folder + '/' + name + '.go') and time.monotonic() < end: time.sleep(0.02)
'''
# Ignores SIGTERM, as does its child in a session of its own; that one has a macOS binary, whose environment nobody can read.
STUBBORN = '''
import os, signal, subprocess, sys, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
child = os.fork()
if not child:
    os.setsid()
    sleeper = subprocess.Popen(['/bin/sleep', '60'], start_new_session=True)
    with open(sys.argv[1] + '/new', 'w') as handle: handle.write(f'{os.getppid()} {os.getpid()} {sleeper.pid}')
    os.rename(sys.argv[1] + '/new', sys.argv[1] + '/pids')
time.sleep(60)
'''


class LockTests(CachesTestCase):
    def setUp(self):
        super().setUp()
        self.count = 0

    def limit(self, heavy):
        host_resources.write_file({**host_resources.default_config(STUDIO), 'maxHeavyJobs': heavy}, self.caches, STUDIO)

    def arguments(self, command, **options):
        settings = {'hardware': [64, 18], 'free': 500, 'caches_dir': str(self.caches), 'wait_timeout': 30, 'build_timeout': 60, **options}
        return [sys.executable, '-B', '-c', DRIVER, str(RUNTIME / 'host_locks.py'), json.dumps(settings), *command]

    def start(self, command, environment=None, **options):
        self.count += 1
        errors = self.home / f'errors-{self.count}'
        with errors.open('w') as handle:
            process = subprocess.Popen(self.arguments(command, **options), stdout=subprocess.PIPE, stderr=handle, text=True,
                                       env=environment or clean_environment())
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        process.errors = errors
        return process

    def job(self, name, environment=None, **options):
        self.addCleanup(self.go, name)
        return self.start([sys.executable, '-c', JOB, str(self.home), name], environment, **options)

    def go(self, name):
        (self.home / (name + '.go')).touch()

    def finish(self, process, name):
        self.go(name)
        self.assertEqual(process.wait(timeout=20), 0, process.errors.read_text())

    def ran(self):
        log = self.home / 'log'
        return [line.split()[0] for line in log.read_text().splitlines()] if log.exists() else []

    def until(self, predicate, message='condition'):
        deadline = time.monotonic() + 20
        while not predicate():
            self.assertLess(time.monotonic(), deadline, message)
            time.sleep(0.02)

    def waits(self, process, reason):
        self.until(lambda: reason in process.errors.read_text(), f'{reason} not reported: {process.errors.read_text()}')

    def occupied(self):
        return host_resources.probe_heavy_slots(self.locks).occupied

    def test_one_slot_runs_one_build_at_a_time(self):
        self.limit(1)
        first = self.job('first', checkout=str(self.home))
        self.until(lambda: self.ran() == ['first'])
        holder, = host_resources.probe_heavy_slots(self.locks).holders
        self.assertEqual((holder['pid'], holder['kind'], holder['weight'], holder['checkout'], holder['boot_time']),
                         (first.pid, 'build', 1, str(self.home), host_resources.boot_time_seconds()))
        # A weight above the limit takes all slots instead of waiting forever.
        second = self.job('second', weight=9)
        self.waits(second, 'heavy_slots_full')
        self.assertEqual(self.ran(), ['first'])
        self.finish(first, 'first')
        self.finish(second, 'second')
        self.assertEqual(self.ran(), ['first', 'second'])
        self.assertEqual((self.locks / 'heavy-slot-0.lock').read_bytes(), b'')

    def test_app_builds_and_one_checkout_run_one_at_a_time_beside_other_builds(self):
        self.limit(4)
        first = self.job('first', app_build=True, checkout=str(self.home))
        self.until(lambda: self.ran() == ['first'])
        app = self.job('app', app_build=True)
        same = self.job('same', checkout=str(self.home / 'Library/..'))
        self.waits(app, 'another app build')
        self.waits(same, 'uses this checkout')
        other = self.job('other')
        self.until(lambda: self.ran() == ['first', 'other'])
        self.assertEqual(self.occupied(), 2)
        self.finish(first, 'first')
        for process, name in [(app, 'app'), (same, 'same'), (other, 'other')]:
            self.finish(process, name)

    def test_a_larger_build_goes_before_later_small_ones(self):
        self.limit(2)
        first = self.job('first')
        self.until(lambda: self.ran() == ['first'])
        large = self.job('large', weight=2)
        self.until(lambda: host_resources.held_by_other(self.locks / host_locks.INTENT)[0])
        small = self.job('small')  # One slot is free, but the larger build waits for both.
        self.waits(small, 'a larger build goes first')
        self.finish(first, 'first')
        self.until(lambda: len(self.ran()) == 2)
        self.assertEqual((self.ran(), self.occupied()), (['first', 'large'], 2))
        self.finish(large, 'large')
        self.finish(small, 'small')

    def test_an_old_checkout_and_new_builds_exclude_each_other(self):
        self.limit(2)
        with (self.caches / 'build.lock').open('a') as legacy:
            fcntl.flock(legacy, fcntl.LOCK_EX)
            waiting = self.job('waiting')
            self.waits(waiting, 'legacy_build_running')
            samples = []
            for _ in range(30):
                samples.append(self.occupied())
                time.sleep(0.03)
            # A slot is held only for the moment of each try.
            self.assertGreaterEqual(samples.count(0), 25, samples)
            self.assertEqual(self.start(['true'], wait_timeout=0.3).wait(timeout=20), 75)
            self.assertEqual(self.ran(), [])
            fcntl.flock(legacy, fcntl.LOCK_UN)
            second = self.job('second')
            self.until(lambda: sorted(self.ran()) == ['second', 'waiting'])
            with self.assertRaises(BlockingIOError):
                fcntl.flock(legacy, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.finish(waiting, 'waiting')
            self.finish(second, 'second')
            fcntl.flock(legacy, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_a_build_inside_a_build_uses_the_same_locks(self):
        self.limit(1)
        show = [sys.executable, '-c', 'import os; print(os.environ["SWITCHBOARD_BUILD_TOKEN"], os.environ["SWITCHBOARD_HELD_LOCKS"])']
        checkout = str(self.home)
        for legacy in ({}, {host_locks.LEGACY_KEY: '1'}):
            nested = [sys.executable, '-c', 'import os, subprocess, sys; print(os.environ["SWITCHBOARD_BUILD_TOKEN"], os.environ["SWITCHBOARD_HELD_LOCKS"], flush=True)\n'
                      'sys.exit(subprocess.call(sys.argv[1:]))', *self.arguments(show, checkout=checkout, wait_timeout=0.5, weight=2)]
            process = self.start(nested, clean_environment(**legacy), checkout=checkout)
            self.assertEqual(process.wait(timeout=20), 0, process.errors.read_text())
            outer, inner = process.stdout.read().splitlines()
            self.assertEqual(outer, inner)
        # Another checkout is another build.
        other = self.start(self.arguments(show, checkout='/', wait_timeout=0.5), checkout=checkout)
        self.assertEqual(other.wait(timeout=20), 75)

    def test_claimed_locks_are_checked(self):
        self.limit(1)
        dump = [sys.executable, '-c', 'import os; print(os.environ["SWITCHBOARD_HELD_LOCKS"])']
        ended = self.start(dump)
        self.assertEqual(ended.wait(timeout=20), 0)
        dead = json.loads(ended.stdout.read())
        me = host_resources.process(os.getpid())
        running = self.job('running')
        self.until(lambda: self.ran() == ['running'])
        holder, = host_resources.probe_heavy_slots(self.locks).holders
        real = {**holder, 'checkout': None, 'locks': ['heavy-slot-0.lock']}
        claims = [dead, {**dead, 'pid': me.pid, 'start_time': me.started},  # A live ancestor that holds nothing.
                  real,  # A real owner that is no ancestor.
                  {**real, 'pid': me.pid, 'start_time': me.started}, {**real, 'locks': []}, {**real, 'locks': ['../build.lock']}, {}, [], 'x']
        for claim in claims:
            token = claim.get('token', 'x') if isinstance(claim, dict) else 'x'
            environment = clean_environment(SWITCHBOARD_HELD_LOCKS=json.dumps(claim), SWITCHBOARD_BUILD_TOKEN=token)
            process = self.start(['true'], environment, wait_timeout=0.3)
            self.assertEqual(process.wait(timeout=20), 75, claim)
        self.finish(running, 'running')
        process = self.start([sys.executable, '-c', 'import os; print(os.environ["SWITCHBOARD_BUILD_TOKEN"])'],
                             clean_environment(SWITCHBOARD_HELD_LOCKS=json.dumps(dead), SWITCHBOARD_BUILD_TOKEN=dead['token']))
        self.assertEqual(process.wait(timeout=20), 0)
        self.assertNotEqual(process.stdout.read().strip(), dead['token'])

    def test_exit_codes(self):
        self.limit(1)
        self.assertEqual(self.start(['/bin/sh', '-c', 'exit 7']).wait(timeout=20), 7)
        self.assertEqual(self.start(['/no/such/command']).wait(timeout=20), 127)
        full = self.start(['true'], free=1)
        self.assertEqual(full.wait(timeout=20), 75)
        self.assertIn('low_disk_space', full.errors.read_text())
        self.assertEqual(self.start(['true'], free=None).wait(timeout=20), 0)
        for operation, options, code in [('timeout', {'build_timeout': 1}, 124), ('signal', {}, 128 + signal.SIGTERM)]:
            process = self.start([sys.executable, '-c', STUBBORN, str(self.home)], **options)
            pids = self.pids(process)
            if operation == 'signal':
                process.send_signal(signal.SIGTERM)
            self.assertEqual(process.wait(timeout=20), code)
            self.assertEqual(self.alive(pids), [])
            self.assertEqual(self.occupied(), 0)
        cli = subprocess.run(['/usr/bin/python3', '-I', '-B', str(RUNTIME / 'host_locks.py'), 'run', '--checkout', str(self.home), '--', '/bin/sh', '-c', 'exit 3'],
                             env=clean_environment(HOME=str(self.home)), capture_output=True, text=True)
        self.assertEqual(cli.returncode, 3, cli.stderr)

    def pids(self, process):
        path = self.home / 'pids'
        self.until(lambda: path.exists() or process.poll() is not None)
        pids = [int(pid) for pid in path.read_text().split()]
        path.unlink()
        for pid in pids:
            self.addCleanup(lambda pid=pid: self.alive([pid]) and os.kill(pid, signal.SIGKILL))
        return pids

    def alive(self, pids):
        return [pid for pid in pids if host_resources.process(pid)]

    def test_a_killed_owner_leaves_no_process(self):
        self.limit(1)
        process = self.start([sys.executable, '-c', STUBBORN, str(self.home)])
        pids = self.pids(process)
        self.assertEqual(len(self.alive(pids)), 3)
        process.kill()
        self.until(lambda: not self.alive(pids), 'a process outlived its killed owner')
        # The files still name the dead build; the next one starts anyway.
        self.assertEqual(self.start(['true']).wait(timeout=20), 0)

    def leftover(self, name, **changes):
        token = 'stale-' + str(os.getpid()) + name
        process = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'], env=clean_environment(SWITCHBOARD_BUILD_TOKEN=token))
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        self.until(lambda: host_resources.build_token(process.pid) == token)
        owner = {'token': token, 'pid': 99_999_999, 'start_time': 1.0, 'boot_time': host_resources.boot_time_seconds(), **changes}
        (self.locks / name).write_text(json.dumps(owner))
        return process

    def test_a_free_lock_file_that_names_a_build_ends_its_processes(self):
        self.limit(1)
        stale = self.leftover('heavy-slot-0.lock')
        self.assertEqual(self.start(['true']).wait(timeout=20), 0)
        self.assertEqual(stale.wait(timeout=5), -signal.SIGTERM)
        earlier = self.leftover('heavy-slot-0.lock', boot_time=5)
        self.assertEqual(self.start(['true']).wait(timeout=20), 0)
        self.assertIsNone(earlier.poll())

    def test_leftovers_that_cannot_be_stopped_keep_the_checkout(self):
        self.limit(1)
        checkout = host_locks.HoldContext(checkout=self.home, caches_dir=self.caches).checkout
        name = 'checkout-' + host_locks.hashlib.sha256(checkout.encode()).hexdigest()[:16] + '.lock'
        stale = self.leftover(name)
        before = (self.locks / name).read_bytes()
        def refuse(pid, number):
            raise PermissionError(1, 'Operation not permitted')
        with patch.object(host_locks.os, 'kill', refuse), patch.object(host_locks, 'STOP_GRACE', 0.1), \
                patch.dict(os.environ, clean_environment(), clear=True):
            with self.assertRaisesRegex(host_locks.LockBusy, 'cannot be stopped'):
                with host_locks.HoldContext(checkout=self.home, caches_dir=self.caches):
                    self.fail('the checkout was given away')
        self.assertIsNone(stale.poll())
        self.assertFalse(host_resources.held_by_other(self.locks / name)[0])
        self.assertEqual((self.locks / name).read_bytes(), before)

    def test_a_replaced_lock_file_is_locked_again(self):
        path = self.locks / 'heavy-slot-0.lock'
        real, calls = fcntl.flock, []
        def flock(descriptor, operation):
            real(descriptor, operation)
            calls.append(operation)
            if len(calls) == 1:
                path.unlink()  # A cleaned cache folder, between open and lock.
            elif len(calls) == 2:
                path.unlink()
                path.touch()
        with patch.object(host_locks.fcntl, 'flock', flock):
            descriptor = host_locks.try_lock(path)
        self.addCleanup(os.close, descriptor)
        self.assertEqual((len(calls), os.fstat(descriptor).st_ino), (3, path.stat().st_ino))
        self.assertIsNone(host_locks.try_lock(path))
        for make in (os.mkfifo, lambda path: path.symlink_to(self.home / 'elsewhere')):
            other = self.locks / 'checkout-x.lock'
            make(other)
            with self.assertRaises(host_locks.LockBusy):
                host_locks.try_lock(other)
            other.unlink()

    def test_break_glass_uses_the_old_lock_alone(self):
        environment = clean_environment(SWITCHBOARD_LEGACY_BUILD_LOCK='1')
        first = self.job('first', environment)
        self.until(lambda: self.ran() == ['first'])
        self.assertTrue(host_resources.probe_legacy_build_lock_exclusive(self.caches))
        self.assertEqual(self.occupied(), 0)
        second = self.job('second', environment)
        self.waits(second, 'build.lock')
        self.finish(first, 'first')
        self.finish(second, 'second')

    def test_the_install_lock_has_a_time_limit(self):
        with host_locks.acquire_app_install_lock(self.caches, 1):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaisesRegex(host_locks.LockBusy, 'installs the app'):
                host_locks.acquire_app_install_lock(self.caches, 0.1)
        host_locks.acquire_app_install_lock(self.caches, 0.1).close()


if __name__ == '__main__':
    unittest.main()
