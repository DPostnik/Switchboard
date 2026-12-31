#!/usr/bin/env python3
"""How much this Mac may do at once: `host-resources.json`, the heavy slots in use and the live state of the host.

The Python side of `Sources/AppCore/HostResourceConfig.swift`: thresholds, field names, validation and formulas are the
same there. Python 3.9 standard library only; runs under `/usr/bin/python3 -I -B` from the app bundle and any project.
"""
import sys

sys.dont_write_bytecode = True

import argparse
import contextlib
import ctypes
import datetime
import fcntl
import json
import math
import os
from pathlib import Path
import re
import stat
from typing import NamedTuple, Optional
import uuid

SCHEMA_VERSION = 1
MAXIMUM_FILE_BYTES = 8192
AUTO = 'auto'
LOCAL_LLM = 'mac-studio-local-llm'
PROFILES = (AUTO, LOCAL_LLM)
BUILD_TOKEN_KEY = 'SWITCHBOARD_BUILD_TOKEN'
BUILD_JOBS_KEY = 'SWITCHBOARD_BUILD_JOBS'
INTEGER_FIELDS = ('maxConcurrentAutonomousWorkers', 'backlogGroomingConcurrency', 'maxHeavyJobs', 'buildJobsPerTask',
                  'fullAppBuildSlotWeight', 'maxBatchSize', 'trainDebounceSeconds', 'maxPendingBranchReady', 'minFreeDiskGB',
                  'slotWaitTimeoutSeconds', 'buildTimeoutSeconds', 'maxVerifySlots', 'maxConcurrentReviews',
                  'maxWarmWorktreeSlots')
FIELDS = INTEGER_FIELDS + ('liveCpuBusyFactor',)


class Tier(NamedTuple):
    name: str
    default_workers: int
    default_grooming: int
    default_heavy: int
    default_app_weight: int
    default_batch: int
    default_min_free_disk_gb: int
    default_pending_branch_ready: int
    max_workers: int
    max_grooming: int
    default_verify_slots: int
    max_verify_slots: int
    default_concurrent_reviews: int
    max_concurrent_reviews: int
    default_warm_worktree_slots: int
    max_warm_worktree_slots: int

    def max_heavy(self, cores):
        return {'low': 2, 'medium': 4}.get(self.name) or min(6, max(1, cores // 2))

    def max_total_threads(self, cores):
        return cores if self.name == 'low' else cores + 2


LOW = Tier('low', 2, 2, 1, 1, 2, 20, 2, 4, 3, 1, 1, 1, 2, 1, 2)
MEDIUM = Tier('medium', 4, 2, 2, 2, 3, 25, 4, 8, 4, 1, 2, 2, 4, 2, 4)
HIGH = Tier('high', 6, 3, 3, 2, 4, 30, 6, 12, 6, 2, 4, 3, 6, 4, 6)


class HardwareProfile:
    def __init__(self, ram_gb, cpu_cores):
        self.ram_gb, self.cpu_cores = ram_gb, max(1, cpu_cores)

    @classmethod
    def current(cls):
        return cls((sysctl_integer(b'hw.memsize', ctypes.c_uint64) or 0) // 2**30, os.cpu_count() or 1)

    @property
    def tier(self):
        if self.ram_gb < 24:
            return LOW
        return HIGH if self.ram_gb >= 48 and self.cpu_cores >= 12 else MEDIUM


def default_caches_dir():
    return Path.home() / 'Library/Caches/Switchboard'


def cli_path():
    return str(Path(__file__).resolve())


# Limits

def _clamp(value, low, high):
    return min(max(value, low), high)


def _unclamped_defaults(tier, profile):
    config = {'schemaVersion': SCHEMA_VERSION, 'profile': profile, 'maxConcurrentAutonomousWorkers': tier.default_workers,
              'backlogGroomingConcurrency': tier.default_grooming, 'maxHeavyJobs': tier.default_heavy, 'buildJobsPerTask': 0,
              'fullAppBuildSlotWeight': tier.default_app_weight, 'liveCpuBusyFactor': 0.75, 'maxBatchSize': tier.default_batch,
              'trainDebounceSeconds': 15, 'maxPendingBranchReady': tier.default_pending_branch_ready,
              'minFreeDiskGB': tier.default_min_free_disk_gb,
              'slotWaitTimeoutSeconds': 600, 'buildTimeoutSeconds': 1200, 'maxVerifySlots': tier.default_verify_slots,
              'maxConcurrentReviews': tier.default_concurrent_reviews,
              'maxWarmWorktreeSlots': tier.default_warm_worktree_slots}
    if profile == LOCAL_LLM:
        config.update(maxConcurrentAutonomousWorkers=5, backlogGroomingConcurrency=2, maxHeavyJobs=2, buildJobsPerTask=6,
                      fullAppBuildSlotWeight=2, maxBatchSize=4)
    return config


def default_config(hardware, profile=AUTO):
    return clamp_config(_unclamped_defaults(hardware.tier, profile if profile in PROFILES else AUTO), hardware)


def _max_jobs_per_slot(config, hardware):
    return max(1, min(hardware.cpu_cores, hardware.tier.max_total_threads(hardware.cpu_cores) // max(1, config['maxHeavyJobs'])))


def clamp_config(config, hardware):
    tier, result = hardware.tier, dict(config)
    ranges = {'maxConcurrentAutonomousWorkers': (1, tier.max_workers), 'backlogGroomingConcurrency': (1, tier.max_grooming),
              'maxHeavyJobs': (1, tier.max_heavy(hardware.cpu_cores)), 'maxBatchSize': (1, 6), 'trainDebounceSeconds': (0, 120),
              'maxPendingBranchReady': (1, 12), 'minFreeDiskGB': (10, 100), 'slotWaitTimeoutSeconds': (60, 1800),
              'buildTimeoutSeconds': (120, 3600), 'maxVerifySlots': (1, tier.max_verify_slots),
              'maxConcurrentReviews': (1, tier.max_concurrent_reviews),
              'maxWarmWorktreeSlots': (1, tier.max_warm_worktree_slots)}
    for name, (low, high) in ranges.items():
        result[name] = _clamp(config[name], low, high)
    jobs, factor = config['buildJobsPerTask'], config['liveCpuBusyFactor']
    result['buildJobsPerTask'] = 0 if jobs <= 0 else _clamp(jobs, 1, _max_jobs_per_slot(result, hardware))
    result['fullAppBuildSlotWeight'] = _clamp(config['fullAppBuildSlotWeight'], 1, result['maxHeavyJobs'])
    result['liveCpuBusyFactor'] = _clamp(float(factor), 0.50, 0.95) if math.isfinite(factor) else 0.75
    return result


def effective_weight(config, requested):
    """The slots that a task takes; a task heavier than the whole pool takes all of it instead of waiting forever."""
    return min(max(1, requested), config['maxHeavyJobs'])


def build_jobs_override(environ=None):
    """The caller's own `SWITCHBOARD_BUILD_JOBS`, or None."""
    try:
        return int((os.environ if environ is None else environ).get(BUILD_JOBS_KEY, ''))
    except ValueError:
        return None


def effective_build_jobs(config, weight=1, hardware=None, env_override=None):
    """Compiler jobs for a task of `weight` slots. The override cannot pass the share of its slots."""
    hardware = hardware or HardwareProfile.current()
    cores, per_slot, slots = hardware.cpu_cores, _max_jobs_per_slot(config, hardware), effective_weight(config, weight)
    if env_override is not None and env_override > 0:
        return min(env_override, cores, per_slot * slots)
    base = config['buildJobsPerTask'] or max(1, min(cores, cores // max(1, config['maxHeavyJobs'])))
    return min(per_slot, base) if weight <= 1 else min(cores, hardware.tier.max_total_threads(cores), base * slots)


# File

def is_own_regular_file(descriptor):
    info = os.fstat(descriptor)
    return stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid()


def _contents(descriptor):
    """At most one byte more than the limit, so a longer file is noticed without being read."""
    data = b''
    while len(data) <= MAXIMUM_FILE_BYTES:
        block = os.pread(descriptor, MAXIMUM_FILE_BYTES + 1 - len(data), len(data))
        if not block:
            break
        data += block
    return data


def _strict_json(data):
    def refuse(constant):
        raise ValueError('not JSON: ' + constant)
    value = json.loads(data.decode('utf-8-sig'), parse_constant=refuse)
    if not isinstance(value, dict):
        raise ValueError('not an object')
    return value


def _number(value, integer):
    """A JSON number as Swift decodes it: an Int field also accepts 3.0, and no field accepts true."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        raise ValueError('not a number')
    if not integer:
        return float(value)
    if value != int(value) or not -2**63 <= value < 2**63:
        raise ValueError('not an integer')
    return int(value)


def read_file(path, hardware):
    """`('loaded', config)`, `('missing', None)` or `('invalid', reason)`. Every sandbox may write to the cache folder, so
    only a small regular file of this user counts."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return 'missing', None
    except OSError as error:
        return 'invalid', error.strerror
    try:
        if not is_own_regular_file(descriptor):
            return 'invalid', 'not a regular file of this user'
        data = _contents(descriptor) if 0 < os.fstat(descriptor).st_size <= MAXIMUM_FILE_BYTES else b''
    except OSError as error:
        return 'invalid', error.strerror
    finally:
        os.close(descriptor)
    if not 0 < len(data) <= MAXIMUM_FILE_BYTES:
        return 'invalid', f'empty, unreadable or larger than {MAXIMUM_FILE_BYTES} bytes'
    try:
        # As in Swift, null counts as an absent field.
        stored = {name: value for name, value in _strict_json(data).items() if value is not None}
        profile = stored.get('profile', AUTO)
        if profile not in PROFILES:
            return 'invalid', f'unknown profile {str(profile)[:40]}'
        config = _unclamped_defaults(hardware.tier, profile)
        for name in ('schemaVersion',) + FIELDS:
            if name in stored:
                config[name] = _number(stored[name], integer=name != 'liveCpuBusyFactor')
        for name in ('updatedAt', 'updatedBy'):
            if name in stored:
                if not isinstance(stored[name], str):
                    raise ValueError(name)
                config[name] = stored[name]
    except (ValueError, OverflowError, RecursionError, TypeError):
        return 'invalid', 'not valid JSON of this schema'
    if config['schemaVersion'] != SCHEMA_VERSION:
        return 'invalid', f"schemaVersion {config['schemaVersion']}"
    return 'loaded', clamp_config(config, hardware)


def _load(caches_dir, hardware):
    state, value = read_file(caches_dir / 'host-resources.json', hardware)
    if state == 'loaded':
        return value, 'file'
    config = default_config(hardware)
    if not (caches_dir / 'locks').is_dir():
        return config, 'defaults'
    # The slots are in use, but nobody can say how many there may be.
    config['maxHeavyJobs'] = min(2, hardware.tier.default_heavy)
    return clamp_config(config, hardware), 'conservative'


def load_config(caches_dir=None, hardware=None):
    return _load(Path(caches_dir or default_caches_dir()), hardware or HardwareProfile.current())[0]


@contextlib.contextmanager
def _write_lock(caches_dir):
    caches_dir.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(caches_dir / 'host-resources.write.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        yield
    finally:
        os.close(descriptor)


def _replace_file(config, caches_dir, hardware, updated_by):
    """Replaces the file as a whole; the caller holds the write lock."""
    stored = clamp_config(config, hardware)
    stored.update(schemaVersion=SCHEMA_VERSION, updatedBy=updated_by,
                  updatedAt=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))
    temporary = caches_dir / f'.host-resources-{uuid.uuid4()}.tmp'
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(descriptor, 'wb') as handle:
            handle.write(json.dumps(stored, indent=2, sort_keys=True).encode() + b'\n')
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, caches_dir / 'host-resources.json')
    except BaseException:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(temporary)
        raise
    return stored


def write_file(config, caches_dir=None, hardware=None, updated_by='cli'):
    """Waits for other writers. Returns what is stored."""
    caches_dir = Path(caches_dir or default_caches_dir())
    with _write_lock(caches_dir):
        return _replace_file(config, caches_dir, hardware or HardwareProfile.current(), updated_by)


# Slots

class SlotProbe(NamedTuple):
    occupied: int
    holders: list  # One dict for each occupied slot whose owner can be read; a build of weight 2 appears twice.

    @property
    def active_tokens(self):
        return {holder['token'] for holder in self.holders if holder.get('token')}

    @property
    def holder_pids(self):
        return {holder['pid'] for holder in self.holders if holder.get('pid')}


def read_holder(descriptor):
    """What the owner of a lock file wrote into it, or None."""
    try:
        data = _contents(descriptor)
        if not 0 < len(data) <= MAXIMUM_FILE_BYTES:
            return None
        holder = {name: value for name, value in _strict_json(data).items() if value is not None}
        if not isinstance(holder.get('token', ''), str):
            return None
        for name in ('pid', 'boot_time', 'start_time'):
            if name in holder:
                holder[name] = _number(holder[name], integer=name == 'pid')
        return holder
    except (OSError, ValueError, OverflowError, RecursionError):
        return None


def held_by_other(path):
    """`(is held exclusively, holder)` of a lock file. Only a shared lock is tried, so a look never takes a lock from a build."""
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return False, None
    try:
        if not is_own_regular_file(descriptor):
            return False, None
        try:
            fcntl.flock(descriptor, fcntl.LOCK_SH | fcntl.LOCK_NB)
            return False, None
        except BlockingIOError:
            return True, read_holder(descriptor)
    except OSError:
        return False, None
    finally:
        os.close(descriptor)


def probe_heavy_slots(locks_dir=None):
    locks_dir = Path(locks_dir or default_caches_dir() / 'locks')
    try:
        names = sorted(name for name in os.listdir(locks_dir) if name.startswith('heavy-slot-') and name.endswith('.lock'))
    except OSError:
        names = []
    held = [holder for is_held, holder in (held_by_other(locks_dir / name) for name in names) if is_held]
    return SlotProbe(len(held), [holder for holder in held if holder is not None])


def probe_legacy_build_lock_exclusive(caches_dir=None):
    """Whether a checkout from before the heavy slots builds now: it holds `build.lock` alone, new builds share it."""
    return held_by_other(Path(caches_dir or default_caches_dir()) / 'build.lock')[0]


# Live state

_libc = ctypes.CDLL(None, use_errno=True)
_libproc = ctypes.CDLL('/usr/lib/libproc.dylib')


def sysctl_integer(name, kind=ctypes.c_int32):
    value = kind(0)
    size = ctypes.c_size_t(ctypes.sizeof(value))
    return value.value if _libc.sysctlbyname(name, ctypes.byref(value), ctypes.byref(size), None, ctypes.c_size_t(0)) == 0 else None


def current_memory_pressure():
    return {1: 'normal', 2: 'warn', 4: 'critical'}.get(sysctl_integer(b'kern.memorystatus_vm_pressure_level'), 'unknown')


def free_disk_gb(path=None):
    """Free GB on the volume of the cache folder, or None when it cannot be read."""
    folder = Path(path or default_caches_dir())
    while not folder.exists() and folder != folder.parent:
        folder = folder.parent
    try:
        info = os.statvfs(folder)
    except OSError:
        return None
    return round(info.f_bavail * info.f_frsize / 2**30, 1)


def boot_time_seconds():
    value = (ctypes.c_int64 * 2)()  # struct timeval
    size = ctypes.c_size_t(ctypes.sizeof(value))
    if _libc.sysctlbyname(b'kern.boottime', value, ctypes.byref(size), None, ctypes.c_size_t(0)) != 0:
        return None
    return value[0] if value[0] > 0 else None


class Process(NamedTuple):
    pid: int
    parent: int
    group: int
    started: float

    def is_same(self, started):
        """With the start time a PID names one process, also after the PID is used again."""
        return started is not None and abs(self.started - started) < 0.001


def process(pid) -> Optional[Process]:
    """A live process of this user from libproc, which also answers under the external boundary; `ps` does not."""
    info = ctypes.create_string_buffer(136)  # struct proc_bsdinfo
    if pid <= 0 or _libproc.proc_pidinfo(pid, 3, ctypes.c_uint64(0), info, len(info)) != len(info):
        return None
    number = lambda offset, size=4: int.from_bytes(info.raw[offset:offset + size], sys.byteorder)
    if number(4) == 5:  # SZOMB
        return None
    return Process(pid, number(16), number(100), number(120, 8) + number(128, 8) / 1_000_000)


def process_table():
    count = _libproc.proc_listallpids(None, 0)
    if count <= 0:
        return {}
    pids = (ctypes.c_int * (count + 256))()
    count = _libproc.proc_listallpids(pids, ctypes.sizeof(pids))
    return {found.pid: found for found in map(process, pids[:max(0, count)]) if found}


def build_token(pid):
    """`SWITCHBOARD_BUILD_TOKEN` a process started with. macOS hides the environment of its own binaries, so None does not
    prove that a process belongs to no build; its parents tell."""
    global _arguments
    if _arguments is None:
        _arguments = ctypes.create_string_buffer(sysctl_integer(b'kern.argmax') or 1 << 20)
    size = ctypes.c_size_t(len(_arguments))
    if _libc.sysctl((ctypes.c_int * 3)(1, 49, pid), 3, _arguments, ctypes.byref(size), None, ctypes.c_size_t(0)) != 0:  # KERN_PROCARGS2
        return None
    data = ctypes.string_at(_arguments, size.value)
    # argc, the executable's path, padding, the arguments, then the environment.
    count, end = int.from_bytes(data[:4], sys.byteorder), data.find(b'\0', 4)
    prefix = BUILD_TOKEN_KEY.encode() + b'='
    if end < 0 or prefix not in data:
        return None
    for entry in data[end:].lstrip(b'\0').split(b'\0')[count:]:
        if entry.startswith(prefix):
            return entry[len(prefix):].decode('utf-8', 'replace') or None
    return None


_arguments = None


def with_descendants(table, roots):
    children, found, waiting = {}, set(), list(roots)
    for entry in table.values():
        children.setdefault(entry.parent, []).append(entry.pid)
    while waiting:
        pid = waiting.pop()
        if pid not in found:
            found.add(pid)
            waiting += children.get(pid, ())
    return found


def tracked_pids(probe, table=None):
    """Every process of the builds that hold a heavy slot: they are counted by their slots."""
    if not probe.holders:
        return set()
    table = process_table() if table is None else table
    tokens = probe.active_tokens
    owners = {holder['pid'] for holder in probe.holders if holder.get('pid', 0) > 1 and holder['pid'] in table
              and ('start_time' not in holder or table[holder['pid']].is_same(holder['start_time']))}
    return with_descendants(table, owners | {pid for pid in table if tokens and build_token(pid) in tokens})


# Command line

def _flag(name):
    return '--' + re.sub(r'(?<=[a-z])(?=[A-Z])', '-', name).lower()


def summary(caches_dir, hardware):
    config, source = _load(caches_dir, hardware)
    return {'config': config, 'source': source, 'path': str(caches_dir / 'host-resources.json'),
            'hardware': {'ramGB': hardware.ram_gb, 'cpuCores': hardware.cpu_cores, 'tier': hardware.tier.name},
            'effectiveBuildJobs': effective_build_jobs(config, 1, hardware, build_jobs_override()),
            'weightedSlotsUsed': probe_heavy_slots(caches_dir / 'locks').occupied,
            'legacyBuildRunning': probe_legacy_build_lock_exclusive(caches_dir),
            'memoryPressure': current_memory_pressure(), 'freeDiskGB': free_disk_gb(caches_dir)}


def main(arguments=None):
    parser = argparse.ArgumentParser(description='Limits for builds, tests and autonomous workers on this Mac (host-resources.json).')
    commands = parser.add_subparsers(dest='command', required=True)
    show = commands.add_parser('show', help='Print the limits in force and the live state')
    change = commands.add_parser('set', help='Change limits; values outside the range of this Mac are clamped',
                                 description='--profile resets every limit to the defaults of that profile, then applies the other '
                                             'flags. Without --profile the flags change only the limits they name.')
    reset = commands.add_parser('reset', help='Return to the defaults of this Mac')
    for command in (show, change, reset):
        command.add_argument('--json', action='store_true', help='Print JSON')
    change.add_argument('--profile', choices=PROFILES)
    for name in FIELDS:
        change.add_argument(_flag(name), dest=name, type=float if name == 'liveCpuBusyFactor' else int, metavar='N')
    options = parser.parse_args(arguments)
    caches_dir, hardware = default_caches_dir(), HardwareProfile.current()
    try:
        if options.command == 'set':
            changes = {name: getattr(options, name) for name in FIELDS if getattr(options, name) is not None}
            if not changes and not options.profile:
                change.error('name at least one limit or --profile')
            with _write_lock(caches_dir):
                state, current = read_file(caches_dir / 'host-resources.json', hardware)
                base = current if state == 'loaded' and not options.profile else _unclamped_defaults(hardware.tier, options.profile or AUTO)
                _replace_file({**base, **changes}, caches_dir, hardware, 'cli')
        elif options.command == 'reset':
            write_file(default_config(hardware), caches_dir, hardware)
    except OSError as error:
        sys.exit(f'host-resources: cannot write {caches_dir / "host-resources.json"}: {error.strerror}')
    result = summary(caches_dir, hardware)
    if options.json:
        print(json.dumps(result, indent=2, sort_keys=True))
        return
    config = result.pop('config')
    for name, value in list(config.items()) + list(result.items()):
        print(f'{name}: {value}')


if __name__ == '__main__':
    main()
