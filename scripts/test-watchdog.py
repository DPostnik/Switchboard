#!/usr/bin/env python3
"""Runs WatchdogRuntime/switchboard-watchdog.sh against small compiled apps in a temporary folder."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).resolve().parent.parent / 'WatchdogRuntime/switchboard-watchdog.sh'
NONCE = '0A1B2C3D-0000-4000-8000-000000000001'
# The same tree and value are in AutonomyWatchdogTests.swift: the script and the app must agree on the hash.
VECTOR = '916b4c72002496355134cd51046aa038905b9432e489eef56ab2714dfb431bfa'

# A real executable, because libproc reports the interpreter for a script. `mode` next to it decides what it does.
APP = r'''
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
static void put(const char *dir, const char *name, const char *text) {
    char path[4096]; snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *file = fopen(path, "a"); if (file) { fputs(text, file); fclose(file); }
}
int main(int argc, char **argv) {
    const char *nonce = "", *attempt = "", *dir = getenv("TEST_WATCHDOG_DIR");
    for (int i = 1; i + 1 < argc; i++) {
        if (!strcmp(argv[i], "--watchdog-boot-nonce")) nonce = argv[i + 1];
        if (!strcmp(argv[i], "--watchdog-attempt")) attempt = argv[i + 1];
    }
    char path[4096], mode[64] = "", line[256], name[256];
    snprintf(path, sizeof path, "%s", argv[0]);
    *strrchr(path, '/') = 0; strcat(path, "/mode");
    FILE *file = fopen(path, "r"); if (file) { fgets(mode, sizeof mode, file); fclose(file); }
    mode_t mask = umask(0); umask(mask);
    snprintf(line, sizeof line, "%s|%s|%s|%d|%03o|%d\n", mode, nonce, attempt, getpgrp() == getpid(), mask, fcntl(9, F_GETFD) >= 0);
    put(dir, "launches", line);
    snprintf(line, sizeof line, "%d", getpid());
    snprintf(name, sizeof name, "boot-pid-%s-attempt-%s", nonce, attempt); put(dir, name, line);
    if (!strcmp(mode, "crash")) return 3;
    if (!strcmp(mode, "stubborn")) signal(SIGTERM, SIG_IGN);
    if (!strcmp(mode, "quit")) { snprintf(name, sizeof name, "clean-quit-%s", nonce); put(dir, name, ""); return 0; }
    if (!strcmp(mode, "healthy") || (!strcmp(mode, "second") && !strcmp(attempt, "2"))) {
        snprintf(name, sizeof name, "health-%s-attempt-%s.json", nonce, attempt); put(dir, name, "{}");
    }
    if (!strcmp(mode, "second") && !strcmp(attempt, "1")) return 3;
    if (!strcmp(mode, "old")) return 0;
    alarm(60);
    for (;;) pause();
}
'''


def bundle_sha256(root):
    entries = []
    for folder, folders, files in os.walk(root):
        for name in folders + files:
            path = Path(folder) / name
            if path.is_symlink():
                kind, value = b'l', os.fsencode(os.readlink(path))
            elif path.is_dir():
                kind, value = b'd', b''
            else:
                kind = b'x' if path.stat().st_mode & 0o111 else b'f'
                value = hashlib.sha256(path.read_bytes()).hexdigest().encode()
            entries.append((os.fsencode(path.relative_to(root)), kind, value))
    return hashlib.sha256(b''.join(kind + b'\0' + name + b'\0' + value + b'\0' for name, kind, value in sorted(entries))).hexdigest()


def write_vector(root):
    (root / 'Contents/MacOS').mkdir(parents=True)
    (root / 'Contents/Empty').mkdir()
    (root / 'Contents/MacOS/Tool').write_text('tool')
    (root / 'Contents/MacOS/Tool').chmod(0o755)
    (root / 'Contents/Ä.txt').write_text('text')
    (root / 'Contents/Ä.txt').chmod(0o644)
    (root / 'Contents/Current').symlink_to('MacOS/Tool')


class WatchdogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tools = tempfile.TemporaryDirectory()
        source = Path(cls.tools.name) / 'app.c'
        source.write_text(APP)
        cls.binary = Path(cls.tools.name) / 'app'
        subprocess.run(['/usr/bin/cc', '-o', cls.binary, source], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.tools.cleanup()

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = self.root = Path(folder.name)
        self.addCleanup(self.stop_apps)
        self.watchdog, self.data, self.ips = root / 'data/watchdog', root / 'data', root / 'ips'
        self.bundle = root / 'build/Switchboard.app'
        self.backup = root / f'build/.replaced/Switchboard-{NONCE}.app'
        self.quarantine = root / 'build/.quarantined'
        self.quarantined = self.quarantine / f'Switchboard-{NONCE}.app'
        self.pending = self.watchdog / f'pending/{NONCE}/Switchboard.app'
        self.snapshot = self.watchdog / f'snapshot-{NONCE}'
        self.failed = self.watchdog / f'failed-state-{NONCE}'
        self.journal = self.watchdog / f'journal-{NONCE}.json'
        for path in (self.watchdog, self.snapshot, self.ips):
            path.mkdir(parents=True)
        self.app(self.bundle, 'old')
        for name in ('metadata.sqlite', 'metadata.sqlite-wal', 'metadata.sqlite-shm', 'scheduled-jobs.json'):
            (self.data / name).write_text('new ' + name)
        for name in ('metadata.sqlite', 'scheduled-jobs.json', 'complete.json'):
            (self.snapshot / name).write_text('saved ' + name)
        for name, age in (('Switchboard-old.ips', 100), ('Switchboard-new.ips', 10), ('Other.ips', 0)):
            (self.ips / name).write_text('private crash text')
            os.utime(self.ips / name, (time.time() - age,) * 2)

    def app(self, path, mode):
        folder = path / 'Contents/MacOS'
        folder.mkdir(parents=True)
        shutil.copy(self.binary, folder / 'Switchboard')
        (folder / 'mode').write_text(mode)

    def stop_apps(self):
        for path in self.watchdog.glob('boot-pid-*'):
            for pid in path.read_text().split():
                try:
                    os.kill(int(pid), signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def command(self, *extra, old_pid=None, sha=None, skip_codesign=True):
        if old_pid is None:
            process = subprocess.Popen(['/usr/bin/true'])
            process.wait()
            old_pid = process.pid
        return ['/bin/sh', SCRIPT, '--protocol-version', '1', '--boot-nonce', NONCE, '--old-pid', str(old_pid),
                '--bundle', self.bundle, '--backup-bundle', self.backup, '--pending-bundle', self.pending,
                '--snapshot-dir', self.snapshot, '--watchdog-dir', self.watchdog, '--data-dir', self.data,
                '--expected-bundle-sha256', sha or bundle_sha256(self.pending), '--expected-team-id', 'TEAM',
                '--expected-cdhash', '0' * 40, '--quarantine-dir', self.quarantine, '--ips-dir', self.ips,
                '--tick-cmd', '/bin/sleep 0.05', *(['--skip-codesign'] if skip_codesign else []), *extra]

    def start(self, command):
        return subprocess.run(command, env={**os.environ, 'TEST_WATCHDOG_DIR': str(self.watchdog)}, umask=0o022,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)

    def run_watchdog(self, mode, *extra, **options):
        self.app(self.pending, mode)
        return self.start(self.command(*extra, **options))

    def recover(self, *extra):
        return self.start(['/bin/sh', SCRIPT, '--protocol-version', '1', '--recover-journal', self.journal,
                           '--ips-dir', self.ips, '--tick-cmd', '/bin/sleep 0.05', *extra])

    def mode(self, bundle):
        return (bundle / 'Contents/MacOS/mode').read_text()

    def phase(self):
        return json.loads(self.journal.read_text())['phase']

    def report(self):
        path = self.watchdog / 'rollback-report.json'
        return json.loads(path.read_text()) if path.exists() else None

    def launches(self, count):
        path = self.watchdog / 'launches'
        for _ in range(100):
            lines = path.read_text().splitlines() if path.exists() else []
            if len(lines) >= count:
                break
            time.sleep(0.05)
        self.assertEqual(len(lines), count, lines)
        return [line.split('|')[0] for line in lines]

    def assert_untouched(self):
        self.assertEqual(self.mode(self.bundle), 'old')
        self.assertFalse(self.backup.exists())
        self.assertEqual((self.data / 'metadata.sqlite').read_text(), 'new metadata.sqlite')

    def assert_rolled_back(self, reason):
        self.assertEqual(self.mode(self.bundle), 'old')
        self.assertFalse(self.backup.exists())
        self.assertTrue(self.quarantined.exists())
        for name in ('metadata.sqlite', 'scheduled-jobs.json'):
            self.assertEqual((self.data / name).read_text(), 'saved ' + name)
            self.assertEqual(stat.S_IMODE((self.data / name).stat().st_mode), 0o600)
            self.assertEqual((self.failed / name).read_text(), 'new ' + name)
        for name in ('metadata.sqlite-wal', 'metadata.sqlite-shm'):
            self.assertFalse((self.data / name).exists())
            self.assertEqual((self.failed / name).read_text(), 'new ' + name)
        report = self.report()
        self.assertIsInstance(report.pop('timestamp'), int)
        self.assertEqual(report, {'reason': reason, 'boot_nonce': NONCE, 'failed_state_dir': str(self.failed), 'ips': 'Switchboard-new.ips'})
        self.assertEqual(self.phase(), 'rolled_back')

    def test_a_healthy_start_keeps_the_new_build(self):
        result = self.run_watchdog('healthy')
        self.assertEqual((result.returncode, result.stderr), (0, ''))
        self.assertEqual((self.mode(self.bundle), self.mode(self.backup), self.phase()), ('healthy', 'old', 'healthy'))
        self.assertIsNone(self.report())
        # Own process group, the caller's umask, and no inherited lock.
        self.assertEqual((self.watchdog / 'launches').read_text(), f'healthy|{NONCE}|1|1|022|0\n')
        self.assertEqual((self.data / 'metadata.sqlite').read_text(), 'new metadata.sqlite')

    def test_the_second_attempt_may_succeed(self):
        self.assertEqual(self.run_watchdog('second').returncode, 0)
        self.assertEqual((self.phase(), self.launches(2)), ('healthy', ['second', 'second']))

    def test_two_crashes_roll_back(self):
        self.assertEqual(self.run_watchdog('crash').returncode, 0)
        self.assert_rolled_back('crash_loop')
        self.assertEqual(self.launches(3), ['crash', 'crash', 'old'])

    def test_two_hangs_are_killed_and_rolled_back(self):
        # One tick counts as a second, so 40 give the app about 2 s to start on a busy Mac.
        self.assertEqual(self.run_watchdog('stubborn', '--attempt-timeout', '40').returncode, 0)
        self.assert_rolled_back('handshake_timeout')
        for attempt in (1, 2):
            pid = int((self.watchdog / f'boot-pid-{NONCE}-attempt-{attempt}').read_text())
            self.assertRaises(ProcessLookupError, os.kill, pid, 0)

    def test_a_running_old_app_is_never_replaced(self):
        old = subprocess.Popen(['/bin/sleep', '60'])
        self.addCleanup(old.wait)
        self.addCleanup(old.kill)
        self.assertEqual(self.run_watchdog('healthy', '--old-pid-timeout', '3', old_pid=old.pid).returncode, 0)
        self.assert_untouched()
        self.assertFalse(self.pending.exists())
        self.assertEqual((self.report()['reason'], self.report()['failed_state_dir']), ('old_pid_timeout', None))
        self.assertFalse((self.watchdog / 'launches').exists())

    def test_sleep_does_not_count_as_waiting(self):
        # Every reading is an hour later: 50 ticks pass, and none of them counts.
        clock, ticks = self.root / 'clock', self.root / 'ticks'
        clock.write_text('1000')
        health = self.watchdog / f'health-{NONCE}-attempt-1.json'
        clock_command = f'n=$(cat "{clock}"); n=$((n + 3600)); echo $n > "{clock}"; echo $n'
        tick_command = f'echo >> "{ticks}"; [ $(wc -l < "{ticks}") -lt 50 ] || touch "{health}"'
        result = self.run_watchdog('hang', '--attempt-timeout', '5', '--clock-cmd', clock_command, '--tick-cmd', tick_command)
        self.assertEqual((result.returncode, self.phase(), self.report()), (0, 'healthy', None))
        self.assertEqual(self.launches(1), ['hang'])

    def test_a_clean_quit_does_not_roll_back(self):
        self.assertEqual(self.run_watchdog('quit').returncode, 0)
        self.assertEqual((self.mode(self.bundle), self.phase(), self.report()), ('quit', 'clean_quit', None))

    def test_a_cancelled_restart_swaps_and_starts_nothing(self):
        (self.watchdog / f'cancel-{NONCE}').write_text('')
        result = self.run_watchdog('healthy')
        self.assertEqual(result.returncode, 0, result.stderr)
        journal = json.loads(self.journal.read_text())
        self.assertEqual((journal['phase'], journal['reason']), ('aborted', 'cancelled'))
        self.assertEqual((self.bundle / 'Contents/MacOS/mode').read_text(), 'old')
        self.assertFalse(self.pending.exists() or self.backup.exists() or (self.watchdog / 'rollback-report.json').exists())
        self.assertFalse((self.watchdog / 'launches').exists())

    def test_a_changed_bundle_is_not_installed(self):
        self.assertEqual(self.run_watchdog('healthy', sha='0' * 64).returncode, 1)
        self.assert_untouched()
        self.assertEqual(self.report()['reason'], 'pending_integrity_mismatch')
        self.assertEqual(self.launches(1), ['old'])

    def test_an_unsigned_bundle_is_not_installed(self):
        self.assertEqual(self.run_watchdog('healthy', skip_codesign=False).returncode, 1)
        self.assert_untouched()
        self.assertEqual(self.report()['reason'], 'pending_integrity_mismatch')

    def test_an_incomplete_snapshot_stops_the_install(self):
        (self.snapshot / 'complete.json').unlink()
        self.assertEqual(self.run_watchdog('healthy').returncode, 1)
        self.assert_untouched()

    def test_an_interrupted_swap_returns_to_the_old_build(self):
        for step in ('swapping', 'backup_moved', 'pending_moved'):
            with self.subTest(step):
                self.setUp()
                self.assertEqual(self.run_watchdog('healthy', '--kill-after-phase', step).returncode, -signal.SIGKILL)
                self.assertEqual(self.recover().returncode, 0)
                self.assert_untouched()
                self.assertEqual((self.report()['reason'], self.phase()), ('swap_interrupted', 'rolled_back'))
                self.assertEqual(self.launches(1), ['old'])
                # A second recovery has nothing left to do.
                self.assertEqual(self.recover().returncode, 0)
                self.assertEqual(self.launches(1), ['old'])

    def test_an_interrupted_rollback_is_finished(self):
        for step in ('rolling_back', 'quarantined', 'bundle_restored', 'state_moved'):
            with self.subTest(step):
                self.setUp()
                self.assertEqual(self.run_watchdog('crash', '--kill-after-phase', step).returncode, -signal.SIGKILL)
                self.assertEqual(self.recover().returncode, 0)
                self.assert_rolled_back('crash_loop')

    def test_launchd_starting_the_script_again_resumes(self):
        self.app(self.pending, 'healthy')
        command = self.command()
        self.assertEqual(self.start(command + ['--kill-after-phase', 'launching']).returncode, -signal.SIGKILL)
        self.assertEqual(self.start(command).returncode, 0)
        self.assertEqual((self.mode(self.bundle), self.phase()), ('healthy', 'healthy'))
        self.assertEqual(self.launches(1), ['healthy'])

    def test_a_missing_backup_leaves_the_state_alone(self):
        self.assertEqual(self.run_watchdog('crash', '--kill-after-phase', 'rolling_back').returncode, -signal.SIGKILL)
        shutil.rmtree(self.backup)
        self.assertEqual(self.recover().returncode, 1)
        self.assertEqual(self.report()['reason'], 'rollback_failed')
        self.assertEqual((self.mode(self.bundle), (self.data / 'metadata.sqlite').read_text()), ('crash', 'new metadata.sqlite'))

    def test_only_one_watchdog_runs(self):
        import fcntl
        with open(self.watchdog / 'watchdog.lock', 'w') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(self.run_watchdog('healthy').returncode, 75)
        self.assert_untouched()

    def test_bad_arguments_change_nothing(self):
        self.app(self.pending, 'healthy')
        for extra in (['--protocol-version', '2'], ['--boot-nonce', '../x'], ['--bundle', 'relative.app'], ['--data-dir', '/'], ['--unknown', '1']):
            self.assertEqual(self.start(self.command(*extra)).returncode, 64, extra)
        self.assert_untouched()
        self.assertFalse(self.journal.exists())

    def test_the_bundle_hash_matches_the_shared_vector(self):
        write_vector(self.pending)
        self.assertEqual(bundle_sha256(self.pending), VECTOR)
        # The vector has no executable, so an accepted hash shows as an installed bundle that cannot start.
        self.assertEqual(self.start(self.command(sha=VECTOR)).returncode, 0)
        self.assertEqual(self.report()['reason'], 'crash_loop')


def run_in_parallel(workers=4):
    """The tests mostly wait and share nothing, so each process takes every fourth one."""
    names = unittest.defaultTestLoader.getTestCaseNames(WatchdogTests)
    parts = [subprocess.Popen([sys.executable, '-B', __file__, *(f'WatchdogTests.{name}' for name in names[index::workers])],
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) for index in range(workers)]
    outputs = [part.communicate()[0] for part in parts]
    print('\n'.join(outputs))
    return any(part.returncode for part in parts)


if __name__ == '__main__':
    if len(sys.argv) > 1:
        unittest.main()
    sys.exit(run_in_parallel())
