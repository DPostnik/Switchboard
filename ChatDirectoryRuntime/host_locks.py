#!/usr/bin/env python3
"""Runs a build or test within the limits of this Mac: `host_locks.py run [--weight N] [--checkout DIR] -- COMMAND`.

Locks are taken in this order: `app-build.lock`, `checkout-<hash>.lock`, `heavy-priority-intent.lock` (a build that needs
several slots goes before smaller ones), `heavy-slot-<n>.lock`, and a shared lock on the old `build.lock`, which a checkout
from before the slots takes alone. Every wait has a limit. Python 3.9 standard library only, as `host_resources.py`.
"""
import sys

sys.dont_write_bytecode = True

import argparse
import contextlib
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import time
import uuid


def _load_sibling(name):
    spec = importlib.util.spec_from_file_location('_swb_' + name, Path(__file__).resolve().parent / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


host_resources = _load_sibling('host_resources')

EXIT_BUSY = 75
EXIT_TIMEOUT = 124
HELD_LOCKS_KEY = 'SWITCHBOARD_HELD_LOCKS'
LEGACY_KEY = 'SWITCHBOARD_LEGACY_BUILD_LOCK'
APP_BUILD, INTENT, LEGACY = 'app-build.lock', 'heavy-priority-intent.lock', 'build.lock'
LOCK_NAME = re.compile(r'app-build\.lock|build\.lock|checkout-[0-9a-f]{16}\.lock|heavy-slot-[0-9]{1,3}\.lock')
POLL_SECONDS = 0.2
# Shorter than the 3 s after which Switchboard kills a stopped worker's processes, this script included.
STOP_GRACE = 2.0


class LockBusy(RuntimeError):
    """The host has no room now; the command did not start. Callers exit with EXIT_BUSY."""


# Lock files

def _open_lock(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    if host_resources.is_own_regular_file(descriptor):
        return descriptor
    os.close(descriptor)
    raise LockBusy(f'{path} is not a regular file of this user')


def try_lock(path, operation=fcntl.LOCK_EX):
    """A descriptor that holds the lock, or None while another process does. A cleaned cache folder replaces the file:
    then the lock of the old file excludes nobody, so the new one is taken."""
    while True:
        try:
            descriptor = _open_lock(path)
        except FileNotFoundError:  # The folder went away after it was made.
            continue
        except OSError as error:
            raise LockBusy(f'cannot open {path}: {error.strerror}') from error
        try:
            fcntl.flock(descriptor, operation | fcntl.LOCK_NB)
            info, current = os.fstat(descriptor), os.stat(path, follow_symlinks=False)
            if (info.st_dev, info.st_ino) == (current.st_dev, current.st_ino):
                return descriptor
        except BlockingIOError:
            os.close(descriptor)
            return None
        except FileNotFoundError:
            pass
        except BaseException:
            os.close(descriptor)
            raise
        os.close(descriptor)


class _Wait:
    """One time limit for all locks of a build; says once what it waits for."""

    def __init__(self, seconds):
        self.seconds, self.deadline, self.reason = seconds, time.monotonic() + seconds, None

    def until(self, attempt, reason=None):
        """`attempt` returns None to try again; it may name the reason itself."""
        while True:
            result = attempt()
            if result is not None:
                return result
            self.say(reason)
            left = self.deadline - time.monotonic()
            if left <= 0:
                raise LockBusy(f'waited {self.seconds:g} s: {self.reason}')
            time.sleep(min(POLL_SECONDS, left))

    def say(self, reason):
        if reason and reason != self.reason:
            self.reason = reason
            print(f'Waiting: {reason}', file=sys.stderr, flush=True)


def acquire_app_install_lock(caches_dir=None, timeout_seconds=600):
    """Only one process replaces the installed app. Returns an open file; closing it frees the lock."""
    path = Path(caches_dir or host_resources.default_caches_dir()) / 'locks/app-install.lock'
    return os.fdopen(_Wait(timeout_seconds).until(lambda: try_lock(path), 'another process installs the app'), 'r+')


# Processes

def _same(table, pid, started):
    return pid in table and table[pid].is_same(started)


def _ancestors(table):
    found, pid = {}, os.getpid()
    while pid in table and pid not in found:
        found[pid] = table[pid]
        pid = table[pid].parent
    return found


def terminate_tree(roots=(), token=None, grace=None):
    """Ends the `roots` (PID and start time) with their groups and descendants, and every process of the build `token`:
    SIGTERM, then SIGKILL after `grace`. Descendants found once stay known when their parent ends first, also in a session of
    their own. Returns the PIDs that are still alive, for example because the external boundary refuses the signal."""
    known, asked = {}, set()
    kill_at = time.monotonic() + (STOP_GRACE if grace is None else grace)
    give_up_at = None
    while True:
        table = host_resources.process_table()
        found = {pid for pid, started in list(known.items()) + list(roots) if _same(table, pid, started)}
        for root, started in roots:
            # A group keeps its number while it has members, also after its leader ended.
            if root not in table or _same(table, root, started):
                found |= {entry.pid for entry in table.values() if entry.group == root}
        if token:
            found |= {pid for pid in table if host_resources.build_token(pid) == token}
        found = {pid for pid in host_resources.with_descendants(table, found) if pid > 1 and pid in table} - set(_ancestors(table))
        known.update((pid, table[pid].started) for pid in found)
        now = time.monotonic()
        if not found or give_up_at and now >= give_up_at:
            return found
        if now >= kill_at:
            give_up_at = give_up_at or now + 1
            number, targets = signal.SIGKILL, found
        else:
            number, targets = signal.SIGTERM, found - asked
            asked |= found
        for pid in targets:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.kill(pid, number)
        time.sleep(0.05)


class Child:
    """The command that runs now, in its own process group so that a stop reaches everything it started."""
    process = None
    started = None
    starting = False
    stop_signal = None
    hold = None

    @classmethod
    def start(cls, args, **kwargs):
        # A stop during the start waits until the process is known; otherwise nothing would end it.
        cls.starting = True
        try:
            cls.process = subprocess.Popen([str(x) for x in args], start_new_session=True, **kwargs)
            found = host_resources.process(cls.process.pid)
            cls.started = found.started if found else None
            if cls.hold and found:
                cls.hold.watch(found)
        finally:
            cls.starting = False
        if cls.stop_signal:
            cls.stop()
        return cls.process

    @classmethod
    def on_signal(cls, number, frame):
        if cls.stop_signal:
            return
        cls.stop_signal = number
        if not cls.starting:
            cls.stop()

    @classmethod
    def stop(cls):
        """End the command and leave; the exit releases the locks."""
        timed_out = cls.stop_signal == signal.SIGALRM
        if timed_out:
            print('The build passed its time limit (buildTimeoutSeconds) and was stopped.', file=sys.stderr, flush=True)
        process = cls.process
        if process and process.returncode is None:
            terminate_tree([(process.pid, cls.started)], cls.hold.own_token if cls.hold else None)
            process.poll()
        sys.exit(EXIT_TIMEOUT if timed_out else 128 + cls.stop_signal)

    @classmethod
    def handle_signals(cls):
        # The child's own session keeps Ctrl-C and a closed terminal from reaching it, so those are passed on as well.
        for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            if signal.getsignal(number) != signal.SIG_IGN:
                signal.signal(number, cls.on_signal)

    @classmethod
    @contextlib.contextmanager
    def limits(cls, hold):
        """Within this block every command belongs to `hold` and all of them together have its time limit."""
        cls.hold = hold
        signal.signal(signal.SIGALRM, cls.on_signal)
        signal.setitimer(signal.ITIMER_REAL, hold.build_timeout)
        try:
            yield
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            cls.hold = None


# Holding

class HoldContext:
    """The locks of one build: `with HoldContext(weight=2, checkout=ROOT) as hold`. Commands get `hold.environment()`; a build
    inside such a command uses the locks of the outer one."""

    def __init__(self, weight=1, checkout=None, app_build=False, kind='build', caches_dir=None, wait_timeout=None, build_timeout=None):
        self.caches = Path(caches_dir or host_resources.default_caches_dir())
        self.locks = self.caches / 'locks'
        self.hardware = host_resources.HardwareProfile.current()
        self.config = host_resources.load_config(self.caches, self.hardware)
        self.weight = host_resources.effective_weight(self.config, weight)
        self.checkout = os.path.realpath(checkout) if checkout else None
        self.app_build, self.kind = app_build, kind
        self.wait_timeout = self.config['slotWaitTimeoutSeconds'] if wait_timeout is None else wait_timeout
        self.build_timeout = self.config['buildTimeoutSeconds'] if build_timeout is None else build_timeout
        self.token = self.held = self.sentinel = self.pipe = self.intent = None
        self.reused = False
        self.files = {}  # Name of a lock file that this process holds -> descriptor.
        self.written = set()  # Descriptors of the files that name this build.
        self.shared = None

    @property
    def own_token(self):
        """The token when all its processes are this build's; inside another build they are not."""
        return None if self.reused else self.token

    @property
    def build_jobs(self):
        return host_resources.effective_build_jobs(self.config, self.weight, self.hardware, host_resources.build_jobs_override())

    def environment(self):
        return {host_resources.BUILD_TOKEN_KEY: self.token, HELD_LOCKS_KEY: json.dumps(self.held)}

    def __enter__(self):
        try:
            self._acquire()
        except BaseException:
            self.release()
            raise
        return self

    def __exit__(self, *_):
        self.release()

    def _acquire(self):
        me = host_resources.process(os.getpid())
        wait = _Wait(self.wait_timeout)
        outer = self._outer_locks()
        self.reused = outer is not None
        self.token = outer['token'] if outer else str(uuid.uuid4())
        self.owner = {'pid': os.getpid(), 'boot_time': host_resources.boot_time_seconds(), 'start_time': me.started if me else None,
                      'token': self.token, 'checkout': self.checkout, 'kind': self.kind, 'weight': self.weight}
        if outer:
            self.weight = host_resources.effective_weight(self.config, outer['weight'])
            if self.app_build and not {APP_BUILD, LEGACY} & set(outer['locks']):
                self._take(wait, APP_BUILD, 'another app build runs')
            self.held = outer
        else:
            if os.environ.get(LEGACY_KEY) == '1':
                self.files[LEGACY] = wait.until(lambda: try_lock(self.caches / LEGACY), 'another build or test run holds build.lock')
            else:
                self._acquire_shared_host(wait)
            for descriptor in self.files.values():
                self._write_owner(descriptor)
            self.held = {**self.owner, 'locks': sorted(self.files)}
        self._start_sentinel()

    def _acquire_shared_host(self, wait):
        free, required = host_resources.free_disk_gb(self.caches), self.config['minFreeDiskGB']
        if free is not None and free < required:
            raise LockBusy(f'low_disk_space: {free} GB free, {required} GB required')
        if self.app_build:
            self._take(wait, APP_BUILD, 'another app build runs')
        if self.checkout:
            name = 'checkout-' + hashlib.sha256(self.checkout.encode()).hexdigest()[:16] + '.lock'
            self._take(wait, name, 'another build or test run uses this checkout')
        slots = wait.until(lambda: self._try_slots(wait))
        self._drop_intent()
        self.files.update(slots)
        for name, descriptor in slots.items():
            self._stop_leftovers(name, descriptor)

    def _take(self, wait, name, reason):
        self.files[name] = wait.until(lambda: try_lock(self.locks / name), reason)
        self._stop_leftovers(name, self.files[name])
        self._write_owner(self.files[name])

    def _try_slots(self, wait):
        """All slots and the shared legacy lock at once, or nothing: a waiting build keeps no slot from others."""
        if self.intent is None and host_resources.held_by_other(self.locks / INTENT)[0]:
            return wait.say('heavy_slots_full, and a larger build goes first')
        slots = {}
        try:
            for index in range(self.config['maxHeavyJobs']):
                name = f'heavy-slot-{index}.lock'
                descriptor = try_lock(self.locks / name)
                if descriptor is not None:
                    slots[name] = descriptor
                if len(slots) == self.weight:
                    self.shared = try_lock(self.caches / LEGACY, fcntl.LOCK_SH)
                    if self.shared is None:
                        return wait.say('legacy_build_running: a checkout from before the heavy slots holds build.lock')
                    taken, slots = slots, {}
                    return taken
        finally:
            for descriptor in slots.values():
                os.close(descriptor)
            slots.clear()
        if self.weight >= 2 and self.intent is None:
            self.intent = try_lock(self.locks / INTENT)
        return wait.say(f"heavy_slots_full: {self.weight} of {self.config['maxHeavyJobs']} slots needed")

    def _write_owner(self, descriptor):
        self.written.add(descriptor)
        os.ftruncate(descriptor, 0)
        os.pwrite(descriptor, json.dumps(self.owner).encode(), 0)

    def _stop_leftovers(self, name, descriptor):
        """The owner of a free lock file that still names a build ended without cleaning up; its processes may live on."""
        left = host_resources.read_holder(descriptor)
        if not left or not left.get('token') or left.get('boot_time') != self.owner['boot_time'] or left['token'] == self.token:
            return
        owner = host_resources.process(left.get('pid', 0))
        if owner and owner.is_same(left.get('start_time')):
            return
        alive = terminate_tree(token=left['token'])
        if alive and name.startswith('checkout-'):
            raise LockBusy(f'processes of an earlier build of this checkout cannot be stopped from here: {sorted(alive)}')

    def _outer_locks(self):
        """`SWITCHBOARD_HELD_LOCKS` when a live ancestor still holds these locks for this checkout, else None. The value alone
        proves nothing: any process can set it, and it outlives its owner."""
        with contextlib.suppress(KeyError, TypeError, ValueError, AttributeError):
            outer = json.loads(os.environ[HELD_LOCKS_KEY])
            names, token = outer['locks'], outer['token']
            ancestors = _ancestors(host_resources.process_table())
            owner = ancestors.get(outer['pid'])
            if (outer['pid'] == os.getpid() or not owner or not owner.is_same(outer['start_time']) or outer['checkout'] != self.checkout
                    or not isinstance(token, str) or not token or token != os.environ.get(host_resources.BUILD_TOKEN_KEY)
                    or type(outer['weight']) is not int or not any(name == LEGACY or name.startswith('heavy-slot-') for name in names)):
                return None
            for name in names:
                if not LOCK_NAME.fullmatch(name):
                    return None
                is_held, written = host_resources.held_by_other((self.caches if name == LEGACY else self.locks) / name)
                if not is_held or not written or any(written.get(key) != outer[key] for key in ('pid', 'token', 'boot_time', 'start_time')):
                    return None
            return outer
        return None

    def _start_sentinel(self):
        """A process that ends the commands when this one is killed and cannot: then its end of the pipe closes."""
        reader, self.pipe = os.pipe()
        environment = {key: value for key, value in os.environ.items() if key not in (host_resources.BUILD_TOKEN_KEY, HELD_LOCKS_KEY)}
        try:
            self.sentinel = subprocess.Popen([sys.executable, '-I', '-B', str(Path(__file__).resolve()), 'sentinel', str(reader)],
                                             pass_fds=(reader,), start_new_session=True, cwd='/', env=environment,
                                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        finally:
            os.close(reader)
        self._tell({'token': self.own_token, 'grace': STOP_GRACE})

    def _tell(self, message):
        with contextlib.suppress(BrokenPipeError):  # Python ignores SIGPIPE. Without its sentinel the build still runs.
            os.write(self.pipe, json.dumps(message).encode() + b'\n')

    def watch(self, process):
        self._tell({'pid': process.pid, 'started': process.started})

    def _drop_intent(self):
        if self.intent is not None:
            os.close(self.intent)
            self.intent = None

    def release(self):
        if self.pipe is not None:
            self._tell({'done': True})
            os.close(self.pipe)
            self.pipe = None
        self._drop_intent()
        for descriptor in self.files.values():
            # An empty file tells the next owner that nothing was left behind.
            if descriptor in self.written:
                with contextlib.suppress(OSError):
                    os.ftruncate(descriptor, 0)
            os.close(descriptor)
        self.files, self.written = {}, set()
        if self.shared is not None:
            os.close(self.shared)
            self.shared = None
        if self.sentinel is not None:
            try:
                self.sentinel.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.sentinel.kill()
                self.sentinel.wait()
            self.sentinel = None


def sentinel(descriptor):
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, signal.SIG_IGN)
    roots, token, grace = [], None, STOP_GRACE
    with os.fdopen(descriptor, 'rb') as pipe:
        for line in pipe:
            message = json.loads(line)
            if message.get('done'):
                return
            if 'pid' in message:
                roots = [(message['pid'], message['started'])]  # Commands run one after the other.
            else:
                token, grace = message['token'], message['grace']
    terminate_tree(roots, token, grace)


def run_locked(command, weight=1, checkout=None, app_build=False, kind='build', caches_dir=None, wait_timeout=None, build_timeout=None):
    """Runs `command` under the locks and returns its exit code, EXIT_BUSY when it did not start or EXIT_TIMEOUT. SIGTERM, SIGINT
    and SIGHUP end the command and raise SystemExit with 128 + signal. For the main thread only."""
    Child.handle_signals()
    try:
        with HoldContext(weight, checkout, app_build, kind, caches_dir, wait_timeout, build_timeout) as hold, Child.limits(hold):
            code = Child.start(command, env={**os.environ, **hold.environment()}).wait()
            return code if code >= 0 else 128 - code
    except LockBusy as error:
        print(f'host-locks: {error}', file=sys.stderr, flush=True)
        return EXIT_BUSY
    except (FileNotFoundError, PermissionError) as error:
        print(f'host-locks: {error}', file=sys.stderr, flush=True)
        return 127


def main():
    parser = argparse.ArgumentParser(description='Runs a build or test within the limits of this Mac (host-resources.json).',
                                     epilog=f'Exit codes: the command\'s own; {EXIT_BUSY} when the host has no room and the command did '
                                            f'not start; {EXIT_TIMEOUT} when it passed the time limit.')
    run = parser.add_subparsers(dest='action', required=True, metavar='run').add_parser('run', help='Run a command under the locks')
    run.add_argument('--weight', type=int, default=1, metavar='N', help='Heavy slots to take (default: 1)')
    run.add_argument('--checkout', metavar='DIR', help='Let no other build or test run use this checkout')
    run.add_argument('--app-build', action='store_true', help='Let no other app build run')
    run.add_argument('--kind', default='build', help='What the lock files call this run (default: build)')
    run.add_argument('--wait-timeout', type=float, metavar='SECONDS', help='Longest wait for the locks (default: slotWaitTimeoutSeconds)')
    run.add_argument('--build-timeout', type=float, metavar='SECONDS', help='Longest run of the command (default: buildTimeoutSeconds)')
    run.add_argument('command', nargs=argparse.REMAINDER, metavar='-- COMMAND')
    options = parser.parse_args()
    command = options.command[1:] if options.command[:1] == ['--'] else options.command
    if not command:
        run.error('name the command after --')
    if any(value is not None and value <= 0 for value in (options.wait_timeout, options.build_timeout)):
        run.error('time limits must be positive')
    sys.exit(run_locked(command, options.weight, options.checkout, options.app_build, options.kind,
                        wait_timeout=options.wait_timeout, build_timeout=options.build_timeout))


if __name__ == '__main__':
    # Internal: only `HoldContext` starts it, with the read end of its pipe.
    if sys.argv[1:2] == ['sentinel'] and len(sys.argv) == 3:
        sentinel(int(sys.argv[2]))
    else:
        main()
