#!/usr/bin/env python3
"""Explicit persistent verification queue. Publication is a separate gated command."""
import argparse
import collections
import concurrent.futures
import copy
import ctypes
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import threading
import time
import tempfile
import uuid

ROOT = Path(__file__).resolve().parent.parent
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import changelog
from app_identity import DISPLAY
sys.dont_write_bytecode = True  # The build copies ChatDirectoryRuntime into the app.
_spec = importlib.util.spec_from_file_location('host_locks', ROOT / 'ChatDirectoryRuntime/host_locks.py')
host_locks = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(host_locks)
host_resources = host_locks.host_resources
BUNDLE = DISPLAY['bundleName']
EXECUTABLE = DISPLAY['executableName']
BUNDLE_EXECUTABLE = f'{BUNDLE}/Contents/MacOS/{EXECUTABLE}'
KINDS = {'build', 'native-tests', 'web-build', 'web-tests', 'verification-tests'}
COMPACT_STATUS_MAX_BYTES = 6000
WAIT_FETCH_TIMEOUT_SECONDS = 15
TRAIN_ISOLATION_TIMEOUT_SECONDS = 1800
TRAIN_POLL_SECONDS = 1.0
ALLOWED_ENV_TEMPLATES = frozenset(('.env.example', '.env.sample', '.env.template'))
FORBIDDEN_SUBMIT_TOP_DIRS = frozenset(('docs', '.build', 'build', '.git'))
GLOB_CHARS = frozenset(('*?[]'))
# "App code": the inputs of scripts/build-app.sh. A change here changes the built Switchboard.app, so it must end with
# the new build installed and the app restarted. `RunningBuild.isAppCode` in the app has the same list; a Swift test
# compares them.
APP_CODE_DIRS = ('Sources', 'Assets', 'BrowserRuntime', 'ChatDirectoryRuntime', 'FunesRuntime', 'MailRuntime', 'NonoRuntime',
                 'SandboxRuntime', 'UserChromeExtension', 'UserChromeRuntime', 'WatchdogRuntime', 'Skills',
                 '.agents/skills/cross-review')
APP_CODE_FILES = frozenset(('Package.swift', 'Package.resolved', 'VERSION', 'app-identity.json',
                            'ChatDirectoryRuntime/host_locks.py', 'ChatDirectoryRuntime/host_resources.py',
                            'guides/permissions/protected-paths.json', 'scripts/app-version.py',
                            'scripts/app_identity.py', 'scripts/build-app.sh',
                            'scripts/build-icon.sh', 'scripts/prepare-nono.py', 'scripts/swift-task.py'))
# Only a change to these files justifies the full native suite without an explicit --allow-full-native-tests.
BUILD_TOOLCHAIN_PATHS = frozenset(('Package.swift', 'Package.resolved', 'scripts/build-app.sh', 'scripts/test.sh',
                                   'scripts/swift-task.py', 'scripts/verify-project.py', 'scripts/verification_snapshot.py',
                                   'ChatDirectoryRuntime/host_locks.py', 'ChatDirectoryRuntime/host_resources.py'))
WEB_CHECKS = frozenset(('web-build', 'web-tests'))
# The inputs of scripts/run-python-checks.py, which compare the Python runtimes with these Swift sources too.
PYTHON_CHECK_DIRS = frozenset(('scripts', '.agents', 'changelog.d', 'Skills'))
PYTHON_CHECK_FILES = frozenset((
    'CHANGELOG.md', 'app-identity.json', '.swiftlint.yml',
    'Sources/ACPAdapter/AntigravityProfile.swift', 'Sources/AgentContract/AgentRuntimeEvents.swift',
    'Sources/AgentContract/AgentValues.swift', 'Sources/AppCore/AccessPresets.swift',
    'Sources/AppCore/AccountLimitsSnapshot.swift', 'Sources/AppCore/AppIdentity.swift',
    'Sources/AppCore/CoordinatorAutomation.swift', 'Sources/AppCore/CoordinatorChatControlRequests.swift',
    'Sources/AppCore/HostResourceConfig.swift', 'Sources/ClaudeAdapter/ClaudeModels.swift',
    'Sources/CodexAdapter/CodexProtocolCompatibility.swift'))
WEB_CACHES = ('.vite', '.cache')
NOT_APP_CODE = re.compile(r'(?:^|/)(?:README\.md|test_[^/]+\.py|[^/]+\.test\.js)$')
BUILD_FROM_MAIN_STEP = 'run `zsh scripts/build-app.sh` from main, then call request_app_restart once'


def is_app_code(path):
    """Whether a repo-relative path changes the built app. Docs and tests inside the runtime folders do not."""
    if path in APP_CODE_FILES:
        return True
    return path.startswith(tuple(d + '/' for d in APP_CODE_DIRS)) and not NOT_APP_CODE.search(path)


LEASE_GUARD = '''
import os, subprocess, sys
lease_fd = int(sys.argv[1])
os.set_inheritable(lease_fd, False)
# Only this waiting process inherits the lease. Build tools and their persistent
# helpers must never receive it. Keep waiting even if the coordinator disappears.
result = subprocess.run(sys.argv[2:], close_fds=True)
sys.exit(result.returncode if result.returncode >= 0 else 128 - result.returncode)
'''


def affects_python_checks(path):
    """Whether a changed path can change the result of scripts/run-python-checks.py."""
    parts = Path(path).parts
    return path in PYTHON_CHECK_FILES or path.startswith(('Package.', 'Tests/Fixtures/')) \
        or len(parts) > 1 and (parts[0] in PYTHON_CHECK_DIRS or parts[0].endswith('Runtime'))


def run_check(argv, *, lease_fd=None, **kwargs):
    if lease_fd is None:
        return subprocess.run(argv, **kwargs)
    return subprocess.run(
        [sys.executable, '-B', '-c', LEASE_GUARD, str(lease_fd), *argv],
        pass_fds=(lease_fd,), **kwargs)


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def command_for(check, scope_reason=None):
    kind = check['kind']
    filters = check.get('filters', [])
    if kind not in KINDS or not isinstance(filters, list) or any(not isinstance(x, str) or not x or x.startswith('-') or '\x00' in x for x in filters):
        raise ValueError('unsupported check or invalid filters')
    if (kind == 'build' or kind.endswith('build')) and filters:
        raise ValueError('build checks do not accept filters')
    if kind == 'verification-tests':
        if filters:
            raise ValueError('verification-tests does not accept filters')
        return ['python3', '-B', 'scripts/test-verification.py'], '.'
    if kind == 'build':
        return ['zsh', 'scripts/build-app.sh'], '.'
    if kind == 'native-tests':
        if not filters and (not isinstance(scope_reason, str) or not scope_reason.strip()):
            raise ValueError('native-tests requires explicit filters or a recorded scope_reason')
        return ['zsh', 'scripts/test.sh', *[v for f in filters for v in ('--filter', f)]], '.'
    if kind == 'web-build':
        return ['npm', 'run', 'build'], 'Web'
    # A batch joins the filters of its tasks, so `all` may stand beside files and covers them.
    files = [f for f in filters if f != 'all']
    if not filters or any(not re.fullmatch(r'src/[A-Za-z0-9_./-]+\.(test|spec)\.[jt]sx?', f) or '..' in Path(f).parts for f in files):
        raise ValueError('web-tests requires explicit src/...test.ts(x) file filters, or `all`')
    return ['npm', 'test'] if 'all' in filters else ['npm', 'test', '--', *files], 'Web'


def is_full_native(check):
    return check['kind'] == 'native-tests' and not check.get('filters')


def full_native_scope_reason(checks, paths, allow=False, scope_reason=None):
    """The scope_reason to record. Refuses the full native suite unless `paths` or an explicit opt-in justify it."""
    if not any(is_full_native(c) for c in checks):
        return scope_reason
    touched = sorted(BUILD_TOOLCHAIN_PATHS.intersection(paths))
    if touched:
        return 'build/toolchain change: ' + ', '.join(touched) if scope_reason is None else scope_reason
    if allow and isinstance(scope_reason, str) and scope_reason.strip():
        return scope_reason
    raise ValueError('the full native suite is refused: no submitted file is a build/toolchain input. Use --native-tests FILTER, '
                     'or pass --allow-full-native-tests --scope-reason "why every test is needed"')


HEAVY_JOB = re.compile(r'(?:python[0-9.]* (?:-I )?\S*(?:swift-task\.py|scripts/perf/)|(?:^|/)xcodebuild(?: |$))', re.I)
DIAGNOSTIC_REPORTS_DIR = Path('/Library/Logs/DiagnosticReports')
LAST_FIXTURE_FILE = Path.home() / 'Library/Caches/Switchboard/last-fixture.txt'
SYSPOLICYD_CRASH_THRESHOLD = 3
SYSPOLICYD_CRASH_WINDOW_SECONDS = 3600
JOBS_NOT_COUNTED = ('heavy jobs not counted: ps cannot run here (for example under the external boundary) and Switchboard '
                    'reported no fresh count; the heavy slots, which replace the shared build lock, still limit builds and tests')


def heavy_job_count(state_dir=None, since=0.0):
    """Heavy slots in use plus heavy jobs outside them, or None when nobody can count the latter. `ps` is setuid and nono
    refuses it, so under the external boundary the count comes from the running app (host-directives.json)."""
    probe = host_resources.probe_heavy_slots()
    try:
        processes = subprocess.check_output(['ps', '-axo', 'pid,command'], text=True, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.CalledProcessError):
        count = app_heavy_job_count(state_dir, since)
        return count if count is None else max(count, probe.occupied)
    tracked = host_resources.tracked_pids(probe)
    return probe.occupied + sum(bool(HEAVY_JOB.search(line)) and int(line.split(None, 1)[0]) not in tracked for line in processes.splitlines())


def app_heavy_job_count(state_dir, since=0.0):
    """The app samples the count about every 30 s. A sample from before `since` (the end of this batch's previous
    check) can still count that finished check, so it is not used."""
    if state_dir is None:
        return None
    from verification_queue import read_host_directives
    directives = read_host_directives(state_dir)
    if not directives or not directives['_app_alive'] or directives['observerAliveAt'] < since:
        return None
    def number(key):
        value = directives.get(key)
        return value if type(value) is int and value >= 0 else None
    slots, external = number('weightedHeavySlotsUsed'), number('externalHeavyJobCount')
    return number('heavyJobCount') if slots is None or external is None else slots + external


def syspolicyd_crash_hold(reports_dir=None, fixture_file=None, now=None):
    """Returns `(count, last_fixture)` when syspolicyd crashed >= 3 times in the last hour, else None."""
    if os.environ.get('SWITCHBOARD_IGNORE_HOST_HEALTH') == '1':
        return None
    folder = Path(reports_dir or os.environ.get('SWITCHBOARD_DIAGNOSTIC_REPORTS_DIR') or DIAGNOSTIC_REPORTS_DIR)
    cutoff = (time.time() if now is None else now) - SYSPOLICYD_CRASH_WINDOW_SECONDS
    count = 0
    try:
        with os.scandir(folder) as entries:
            for entry in entries:
                if not (entry.name.startswith('syspolicyd-') and entry.name.endswith('.ips')):
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if entry.is_file(follow_symlinks=False) and info.st_mtime >= cutoff:
                    count += 1
    except OSError:
        return None
    if count < SYSPOLICYD_CRASH_THRESHOLD:
        return None
    fixture = None
    target = Path(fixture_file or os.environ.get('SWITCHBOARD_LAST_FIXTURE_FILE') or LAST_FIXTURE_FILE)
    try:
        data = target.read_bytes()
        if len(data) <= 4096:
            cleaned = ''.join(ch for ch in data.decode('utf-8', 'replace') if ord(ch) >= 32 and ch != '\x7f').strip()
            if cleaned:
                parts = [p for p in cleaned.split('/') if p]
                if cleaned.startswith('/') and len(parts) >= 3 and parts[-2] == 'MacOS':
                    fixture = '/'.join(parts[-3:])
                elif cleaned.startswith('/') and len(parts) >= 2:
                    fixture = '/'.join(parts[-2:])
                else:
                    fixture = cleaned
                fixture = fixture[:159] + '…' if len(fixture) > 160 else fixture
    except OSError:
        pass
    return count, fixture or 'none recorded'


def slot_weight(check):
    """The heavy slots that a check takes, before the limit of this Mac."""
    return host_resources.load_config()['fullAppBuildSlotWeight'] if check['kind'] == 'build' else 1


def preflight(state_dir=None, since=0.0, weight=1):
    """A courtesy check before heavy checks, not a security control: whether this Mac has room for `weight` more heavy slots.
    The 1-minute load is reported but never defers, because it stays high for a minute after the last job ends."""
    if platform.system() != 'Darwin':
        raise ValueError('heavy verification requires the configured macOS host')
    hold = syspolicyd_crash_hold()
    if hold is not None:
        from verification_queue import VerificationDeferred
        count, fixture = hold
        raise VerificationDeferred(
            f'host health hold: syspolicyd crashed {count} times in 1h '
            f'(threshold: {SYSPOLICYD_CRASH_THRESHOLD}); last fixture: {fixture}; no check launched'
        )
    host = f'load {os.getloadavg()[0]:.2f}, cores {os.cpu_count() or 1}'
    config, free, pressure = host_resources.load_config(), host_resources.free_disk_gb(), host_resources.current_memory_pressure()
    count = heavy_job_count(state_dir, since)
    used = host_resources.probe_heavy_slots().occupied if count is None else count
    slots = host_resources.effective_weight(config, weight)
    reason = None
    if free is not None and free < config['minFreeDiskGB']:
        reason = f"low_disk_space: {free} GB free, {config['minFreeDiskGB']} GB required"
    elif pressure in ('warn', 'critical'):
        reason = f'memory_pressure: {pressure}'
    elif host_resources.probe_legacy_build_lock_exclusive():
        reason = 'legacy_build_running: a checkout from before the heavy slots holds build.lock'
    elif used + slots > config['maxHeavyJobs']:
        reason = f"heavy jobs {used}, {slots} more needed, limit {config['maxHeavyJobs']}"
    if reason:
        from verification_queue import VerificationDeferred
        raise VerificationDeferred(f'host busy: {reason}, {host}; no check launched')
    if count is None:
        print(f'preflight: {host}; {JOBS_NOT_COUNTED}', file=sys.stderr, flush=True)


EPHEMERAL_SHIMS = re.compile(r'(?:/private)?/tmp/nono-tool-sandbox-[^/]+/shims/?')


def stable_path(path):
    """PATH without the shim folder that nono makes anew for each process; `submit` and `run` are two of them."""
    return path and os.pathsep.join(entry for entry in path.split(os.pathsep) if not EPHEMERAL_SHIMS.fullmatch(entry))


def fingerprint(checkout):
    path = stable_path(os.environ.get('PATH'))
    versions = {}
    for tool, argv in [('swift', ['swift', '--version']), ('node', ['node', '--version']), ('npm', ['npm', '--version']), ('xcode', ['xcodebuild', '-version'])]:
        try:
            result = subprocess.run(argv, capture_output=True, text=True, timeout=20)
            versions[tool] = {'executable': shutil.which(argv[0], path=path), 'exit': result.returncode, 'version': (result.stdout + result.stderr).strip()}
        except (OSError, subprocess.TimeoutExpired) as error:
            versions[tool] = {'error': str(error)}
    files = ['Package.swift', 'Package.resolved', 'Web/package.json', 'Web/package-lock.json', 'scripts/build-app.sh', 'scripts/test.sh', 'scripts/swift-task.py']
    environment = {key: os.environ.get(key) for key in ['DEVELOPER_DIR', 'SDKROOT', 'SWIFT_EXEC', 'SWIFTFLAGS', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'SWITCHBOARD_INDEX_STORE', 'SWITCHBOARD_SIGN_IDENTITY', 'SWITCHBOARD_DATA_ROOT']}
    environment['PATH'] = path
    return {'environment': environment, 'tools': versions, 'inputs': {p: digest(checkout / p) for p in files if (checkout / p).is_file()}, 'platform': platform.platform()}


def emit(value):
    print(json.dumps(value, indent=2, ensure_ascii=False, default=str))


def serialized_utf8_len(value):
    return len(json.dumps(value, indent=2, ensure_ascii=False, default=str).encode('utf-8'))


def _git_env():
    env = dict(os.environ)
    env['GIT_OPTIONAL_LOCKS'] = '0'
    return env


def _origin_main_sha(repo):
    if repo is None:
        return None
    try:
        result = subprocess.run(
            ['git', '-C', str(repo), 'rev-parse', '--verify', 'origin/main^{commit}'],
            capture_output=True, text=True, env=_git_env(),
        )
        if result.returncode == 0:
            return result.stdout.strip() or None
    except OSError:
        pass
    return None


_POOL_SLOT_RE = re.compile(r'^slot-[0-9]+$')


def pool_slot_worktree_root(path):
    """Return the top-level path when `path` is inside a linked git worktree warm pool slot (`slot-<digits>`), else None."""
    if path is None:
        return None
    target = Path(path)
    if not target.exists():
        return None
    env = _git_env()
    res = subprocess.run(
        ['git', '-C', str(target), 'rev-parse', '--show-toplevel', '--git-dir', '--git-common-dir'],
        capture_output=True, text=True, env=env,
    )
    if res.returncode != 0:
        return None
    lines = res.stdout.splitlines()
    if len(lines) < 3:
        return None
    toplevel = Path(lines[0].strip())
    if not _POOL_SLOT_RE.fullmatch(toplevel.name):
        return None
    git_dir = os.path.realpath(os.path.join(str(target), lines[1].strip()))
    common_dir = os.path.realpath(os.path.join(str(target), lines[2].strip()))
    return toplevel if git_dir != common_dir else None


def refuse_pool_slot(action, paths, solo=False):
    """Block queue submission/install from warm linked worktree pool slots unless `--solo` is explicitly set."""
    if solo:
        return
    for candidate in paths:
        slot_root = pool_slot_worktree_root(candidate)
        if slot_root is not None:
            raise ValueError(
                f'{action} refused from warm worktree pool slot ({slot_root}): linked worktree pool slots run with '
                '--pool-no-restart and do not have request_app_restart, so installing here stalls in waiting_for_restart. '
                'Commit your changes with changelog.d/<slug>.md and call park_branch (set needs_manual_live: true and '
                'verify_hint when a manual live check is required) so BatchReleaseCoordinator handles build and automatic '
                'restart. Pass --solo only for an explicit manual override.'
            )


def validate_worktree(repo, worktree_path):
    """Verify worktree_path is a checkout belonging to the same git common dir as repo."""
    wt = Path(worktree_path)
    if not wt.is_dir():
        raise ValueError(f'worktree does not exist: {worktree_path}')
    env = _git_env()
    repo_res = subprocess.run(['git', '-C', str(repo), 'rev-parse', '--git-common-dir'], capture_output=True, text=True, env=env)
    if repo_res.returncode != 0:
        raise ValueError(f'not a git repository: {repo}')
    wt_res = subprocess.run(['git', '-C', str(wt), 'rev-parse', '--git-common-dir'], capture_output=True, text=True, env=env)
    if wt_res.returncode != 0:
        raise ValueError(f'worktree is not a git checkout: {worktree_path}')
    repo_common = os.path.realpath(os.path.join(str(repo), repo_res.stdout.strip()))
    wt_common = os.path.realpath(os.path.join(str(wt), wt_res.stdout.strip()))
    if repo_common != wt_common:
        raise ValueError(f'worktree {worktree_path} does not belong to repository {repo}')
    return wt.resolve()


def _truncate_str(value, limit):
    if not isinstance(value, str) or len(value) <= limit:
        return value, False
    if limit <= 1:
        return value[:limit], True
    return value[:limit - 1] + '…', True


TASK_TRAIN_FIELDS = ('commit_message', 'touched_targets', 'train_eligible', 'skip_count', 'eligible_wait_seconds', 'wake_sent_at', 'train_id')


def _compact_train(train):
    if train is None:
        return None
    keep = ('id', 'state', 'batch_id', 'base_head_sha', 'verified_head_sha', 'task_ids', 'survivor_task_ids', 'culprit_task_ids',
            'conflict_task_ids', 'leader_pid', 'deadline_at', 'attempts', 'infra_retries', 'detail')
    view = {k: train[k] for k in keep if train[k] not in (None, [])}
    view['detail'] = _truncate_str(train['detail'], 160)[0]
    return view


def _compact_health(health):
    return health and dict(health, detail=_truncate_str(health['detail'], 160)[0])


def compact_status_output(queue, now, requester=None, directives=None, install_lease=None, max_bytes=COMPACT_STATUS_MAX_BYTES):
    """Build a bounded compact status view (<= max_bytes UTF-8) without altering status.json."""
    from verification_queue import TERMINAL, requester_key
    proj = queue.projection(now=now)
    caller_key = requester_key(requester)
    slot = copy.deepcopy(proj['release_slot'])
    if slot and slot['slot_kind'] == 'solo':
        slot = {k: v for k, v in slot.items() if k not in ('participant_requesters', 'train_id', 'train_leader', 'reclaim_reason')}
    for t in proj['tasks']:
        for field in TASK_TRAIN_FIELDS:
            # The message is long and in `status --task`; empty fields say nothing.
            if field == 'commit_message' or not t[field]:
                del t[field]
    slot_batch_id = slot['batch_id'] if slot else None

    pinned_task_ids = set()
    for t in proj['tasks']:
        t_req = queue.task_requester(t['id']) if caller_key is not None else None
        if (caller_key is not None and requester_key(t_req) == caller_key) or (slot_batch_id is not None and t['batch_id'] == slot_batch_id):
            pinned_task_ids.add(t['id'])
    pinned_batch_ids = set()
    if slot_batch_id is not None:
        pinned_batch_ids.add(slot_batch_id)
    for t in proj['tasks']:
        if t['id'] in pinned_task_ids and t['batch_id']:
            pinned_batch_ids.add(t['batch_id'])

    active_tasks_all = [t for t in proj['tasks'] if t['status'] not in TERMINAL]
    terminal_tasks_all = [t for t in proj['tasks'] if t['status'] in TERMINAL]
    active_tasks_all.sort(key=lambda t: (t['id'] not in pinned_task_ids, -(t.get('updated_at') or t.get('created_at') or 0)))
    terminal_tasks_all.sort(key=lambda t: (t['id'] not in pinned_task_ids, -(t.get('updated_at') or t.get('created_at') or 0)))

    active_batches_all = [b for b in proj['batches'] if b['status'] not in TERMINAL]
    terminal_batches_all = [b for b in proj['batches'] if b['status'] in TERMINAL]
    active_batches_all.sort(key=lambda b: (b['id'] not in pinned_batch_ids, -(b.get('created_at') or 0)))
    terminal_batches_all.sort(key=lambda b: (b['id'] not in pinned_batch_ids, -(b.get('finished_at') or b.get('created_at') or 0)))

    recent_limit = 5
    recent_tasks = copy.deepcopy(terminal_tasks_all[:recent_limit])
    recent_batches = copy.deepcopy(terminal_batches_all[:recent_limit])
    active_tasks = copy.deepcopy(active_tasks_all)
    active_batches = copy.deepcopy(active_batches_all)
    waitlist = copy.deepcopy(proj['waitlist'])
    truncated = {}
    if len(terminal_tasks_all) > recent_limit:
        truncated['recent_tasks'] = len(terminal_tasks_all) - recent_limit
    if len(terminal_batches_all) > recent_limit:
        truncated['recent_batches'] = len(terminal_batches_all) - recent_limit

    payload = {
        'compactVersion': 1,
        'view': 'compact',
        'full_command': 'python3 scripts/verify-project.py status --full',
        'status_file': str(queue.root / 'status.json'),
        'slot_generation': proj['slot_generation'],
        'release_slot': slot,
        'waitlist': waitlist,
        'active_train': _compact_train(proj['active_train']),
        'base_health': _compact_health(proj['base_health']),
        'install_lease': copy.deepcopy(install_lease),
        'observer_active': bool(directives and directives.get('_observer_active')),
        'restart_pending': bool(directives and directives.get('_restart_pending')),
        'active_batches': active_batches,
        'active_tasks': active_tasks,
        'recent_batches': recent_batches,
        'recent_tasks': recent_tasks,
        'counts': {
            'tasks_total': len(proj['tasks']),
            'tasks_active': len(active_tasks_all),
            'batches_total': len(proj['batches']),
            'batches_active': len(active_batches_all),
        },
        'truncated_counts': truncated,
    }

    def bump(key, n=1):
        truncated[key] = truncated.get(key, 0) + n

    def drop_from(items, key, is_pinned, allow_pinned=False, keep_min=0):
        while len(items) > keep_min and serialized_utf8_len(payload) > max_bytes:
            idx = None
            for i in range(len(items) - 1, -1, -1):
                if not is_pinned(items[i]):
                    idx = i
                    break
            if idx is None:
                if not allow_pinned:
                    break
                idx = len(items) - 1
            items.pop(idx)
            bump(key)

    def is_pinned_batch(b):
        return b['id'] in pinned_batch_ids

    def is_pinned_task(t):
        return t['id'] in pinned_task_ids

    def is_pinned_waiter(w):
        return caller_key is not None and requester_key(w.get('requester')) == caller_key

    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['recent_batches'], 'recent_batches', is_pinned_batch, allow_pinned=False)
        drop_from(payload['recent_batches'], 'recent_batches', is_pinned_batch, allow_pinned=True)
    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['recent_tasks'], 'recent_tasks', is_pinned_task, allow_pinned=False)
        drop_from(payload['recent_tasks'], 'recent_tasks', is_pinned_task, allow_pinned=True)
    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['active_batches'], 'active_batches', is_pinned_batch, allow_pinned=False)
    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['active_tasks'], 'active_tasks', is_pinned_task, allow_pinned=False)
    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['waitlist'], 'waitlist', is_pinned_waiter, allow_pinned=False)

    # Trim long text fields (blocker/title) before dropping pinned items.
    for limit in (160, 80, 40):
        if serialized_utf8_len(payload) <= max_bytes:
            break
        trimmed = 0
        for section in ('active_batches', 'active_tasks', 'recent_batches', 'recent_tasks', 'waitlist'):
            for item in payload[section]:
                for field in ('blocker', 'title'):
                    if field in item and isinstance(item[field], str):
                        new_val, changed = _truncate_str(item[field], limit)
                        if changed:
                            item[field] = new_val
                            trimmed += 1
        if isinstance(payload['release_slot'], dict) and isinstance(payload['release_slot'].get('holder_title'), str):
            new_val, changed = _truncate_str(payload['release_slot']['holder_title'], limit)
            if changed:
                payload['release_slot']['holder_title'] = new_val
                trimmed += 1
        if isinstance(payload['install_lease'], dict) and isinstance(payload['install_lease'].get('tasks'), list):
            for t in payload['install_lease']['tasks']:
                if isinstance(t.get('title'), str):
                    new_val, changed = _truncate_str(t['title'], limit)
                    if changed:
                        t['title'] = new_val
                        trimmed += 1
        if trimmed:
            bump('fields_trimmed', trimmed)

    # Last resort if pinned items alone exceed max_bytes: trim pinned lists from the tail while preserving slot batch.
    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['active_tasks'], 'active_tasks', lambda t: False, allow_pinned=True, keep_min=1 if payload['active_tasks'] else 0)
    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['active_batches'], 'active_batches', lambda b: b['id'] == slot_batch_id, allow_pinned=True, keep_min=1 if payload['active_batches'] else 0)
    if serialized_utf8_len(payload) > max_bytes:
        drop_from(payload['waitlist'], 'waitlist', lambda w: False, allow_pinned=True, keep_min=0)
    if serialized_utf8_len(payload) > max_bytes:
        for b in payload['active_batches']:
            if isinstance(b.get('checks'), list):
                b['checks'] = [c.get('kind', c) if isinstance(c, dict) else c for c in b['checks']]
        drop_from(payload['active_tasks'], 'active_tasks', lambda t: False, allow_pinned=True, keep_min=0)
        drop_from(payload['active_batches'], 'active_batches', lambda b: False, allow_pinned=True, keep_min=0)
    if serialized_utf8_len(payload) > max_bytes and payload['active_train']:
        payload['active_train'] = {k: payload['active_train'].get(k) for k in ('id', 'state', 'batch_id')}
        bump('fields_trimmed')

    return payload


def batch_detail_output(queue, batch_id, now, install_lease=None):
    batch = queue.batch(batch_id)
    if batch is None:
        raise KeyError(f'unknown batch: {batch_id}')
    tasks = [queue.status(tid) for tid in batch['spec'].get('task_ids', [])]
    return {
        'compactVersion': 1,
        'view': 'batch',
        'batch_id': batch_id,
        'batch': batch,
        'tasks': [t for t in tasks if t is not None],
        'release_slot': queue.release_slot(now),
        'install_lease': install_lease,
    }


def task_detail_output(queue, task_id, now, install_lease=None):
    task = queue.status(task_id)
    if task is None:
        raise KeyError(f'unknown task: {task_id}')
    batch = queue.batch(task['batch_id']) if task.get('batch_id') else None
    return {
        'compactVersion': 1,
        'view': 'task',
        'task': task,
        'batch': batch,
        'release_slot': queue.release_slot(now),
        'install_lease': install_lease,
    }


def _compact_batch_result(queue, batch_id, now, **extra):
    batch = queue.batch(batch_id)
    task_ids = batch['spec'].get('task_ids', []) if batch else []
    tasks = []
    for tid in task_ids:
        t = queue.status(tid)
        if t is not None:
            tasks.append({'id': tid, 'status': t['status'], 'detail': t['detail']})
    result = {
        'compactVersion': 1,
        'batch_id': batch_id,
        'status': batch['status'] if batch else None,
        'tasks': tasks,
        'release_slot': queue.release_slot(now),
        'install_lease': lease_view(queue, now),
    }
    result.update(extra)
    return result


def touched_target(path):
    """The Swift module of a source or test file, else the top-level folder (or the root file itself)."""
    parts = Path(path).parts
    return parts[1] if parts[0] in ('Sources', 'Tests') and len(parts) > 2 else parts[0]


def submit_task_object(queue, repo, state_dir, task, requester=None, policy_paths=None):
    """Validate checks/restrictions, materialize snapshot, fingerprint toolchain and submit task.

    `policy_paths` are the paths that may justify the full native suite; by default those of the task itself."""
    for check in task.get('checks', []):
        # The changed paths, and so a missing scope_reason of a full native run, are known only after the snapshot below.
        pending_reason = is_full_native(check) and task.get('scope_reason') is None
        command_for(check, 'pending' if pending_reason else task.get('scope_reason'))
    if not task.get('checks'):
        raise ValueError('task requires checks')
    if type(task.get('allow_full_native_tests', False)) is not bool:
        raise ValueError('allow_full_native_tests must be a boolean')
    if 'web_source_root' in task:
        task['web_source_root'] = str(validate_worktree(repo, task['web_source_root']))
    patch = Path(task['patch'])
    task['patch'] = str(patch.resolve(strict=True))
    task['patch_digest'] = digest(patch)
    restrictions = task.get('restrictions', {})
    if set(restrictions) - {'allow_tests', 'allow_publish'} or any(type(v) is not bool for v in restrictions.values()):
        raise ValueError('unsupported restriction policy')
    if restrictions.get('allow_tests') is False and any(c['kind'].endswith('tests') for c in task['checks']):
        raise ValueError('tests prohibited by task restrictions')
    from verification_snapshot import create_snapshot
    task['base'] = subprocess.check_output(
        ['git', '-C', str(repo), 'rev-parse', '--verify', task['base'] + '^{commit}'],
        text=True, env=_git_env(),
    ).strip()
    ancestors = dependency_tasks(queue, task.get('dependencies', []))
    if any(t['base'] != task['base'] for t in ancestors):
        raise ValueError('dependencies must share the task base commit')
    snapshot_key = hashlib.sha256(
        json.dumps([task['base'], task['id'], task['patch_digest'], [t['snapshot_id'] for t in ancestors]]).encode()
    ).hexdigest()
    destination = state_dir.resolve() / 'snapshots' / snapshot_key
    if destination.exists():
        from verification_snapshot import verify_snapshot
        manifest = verify_snapshot(repo, destination / 'manifest.json')
    else:
        from verification_queue import canonical_snapshot_tasks
        snapshot_tasks, aliases = canonical_snapshot_tasks(ancestors + [task])
        manifest = create_snapshot(repo, task['base'], snapshot_tasks, destination)
    scope_reason = full_native_scope_reason(task['checks'], manifest['tasks'][-1]['paths'] if policy_paths is None else policy_paths,
                                            task.get('allow_full_native_tests', False), task.get('scope_reason'))
    if scope_reason is not None:
        task['scope_reason'] = scope_reason
    task.setdefault('touched_targets', sorted({touched_target(path) for path in manifest['tasks'][-1]['paths']}))
    task['snapshot_id'] = manifest['digest']
    task['base'] = manifest['base']
    task['patch'] = str(destination.resolve() / manifest['tasks'][-1]['patch'])
    task['toolchain'] = fingerprint(repo)
    if any(c['kind'] == 'native-tests' for c in task['checks']) and not any(c['kind'] == 'build' for c in task['checks']):
        task['checks'].insert(0, {'kind': 'build', 'filters': []})
    return queue.submit(task, requester=requester)


def refuse_private_path(rel):
    """Refuse a repo-relative path in a forbidden folder and a secret env file."""
    parts = Path(rel).parts
    if parts[0] in FORBIDDEN_SUBMIT_TOP_DIRS:
        raise ValueError(f'forbidden path: {rel}')
    for part in parts:
        if part == '.env' or (part.startswith('.env.') and part not in ALLOWED_ENV_TEMPLATES):
            raise ValueError(f'secret env file cannot be submitted: {rel}')


def validate_submit_file(src_root, raw_path):
    """Validate a repo-relative path for submit-files. Rejects secrets, ignored files, globs, and escapes."""
    if not isinstance(raw_path, str) or not raw_path or '\x00' in raw_path:
        raise ValueError(f'invalid file path: {raw_path!r}')
    if any(ch in raw_path for ch in GLOB_CHARS):
        raise ValueError(f'glob patterns are not allowed in --files: {raw_path}')
    if raw_path.startswith('~') or Path(raw_path).is_absolute():
        raise ValueError(f'file path must be relative to the repository: {raw_path}')
    p = Path(raw_path)
    if '..' in p.parts or not p.parts:
        raise ValueError(f'path traversal is not allowed in --files: {raw_path}')
    rel = p.as_posix()
    while rel.startswith('./'):
        rel = rel[2:]
    if not rel or rel == '.':
        raise ValueError(f'invalid file path: {raw_path!r}')
    refuse_private_path(rel)
    parts = Path(rel).parts
    src_resolved = src_root.resolve()
    full = src_root / rel
    cur = src_root
    for part in parts[:-1]:
        cur = cur / part
        if cur.exists() or cur.is_symlink():
            if not cur.resolve().is_relative_to(src_resolved):
                raise ValueError(f'symlink escape in parent path: {rel}')
    if full.is_symlink():
        raise ValueError(f'symlinks cannot be submitted: {rel}')
    elif full.exists():
        if full.is_dir():
            raise ValueError(f'directories cannot be submitted directly (list files explicitly): {rel}')
        if not full.resolve().is_relative_to(src_resolved):
            raise ValueError(f'path escapes repository: {rel}')
    ignored = subprocess.run(
        ['git', '-C', str(src_root), 'check-ignore', '-q', '--', rel],
        capture_output=True, env=_git_env(),
    )
    if ignored.returncode == 0:
        raise ValueError(f'gitignored file cannot be submitted: {rel}')
    # The snapshot checks the submitted tree as well; here the refusal names the file before a patch is made.
    if parts[0] == changelog.FRAGMENT_DIR and full.exists():
        changelog.parse_fragment(rel, full.read_bytes())
    return rel


def generate_files_patch(src_root, base_sha, rel_files):
    """Build an explicit git patch for rel_files relative to base_sha without mutating .git/index."""
    env = _git_env()
    deduped = list(dict.fromkeys(rel_files))
    in_base = subprocess.run(
        ['git', '-C', str(src_root), 'ls-tree', '-r', '--name-only', '-z', base_sha, '--', *deduped],
        capture_output=True, env=env, check=True,
    ).stdout
    base_set = {p for p in in_base.decode('utf-8', errors='surrogateescape').split('\x00') if p}
    in_index = subprocess.run(
        ['git', '-C', str(src_root), 'ls-files', '-z', '--', *deduped],
        capture_output=True, env=env, check=True,
    ).stdout
    index_set = {p for p in in_index.decode('utf-8', errors='surrogateescape').split('\x00') if p}
    tracked_set = base_set | index_set
    tracked = [f for f in deduped if f in tracked_set]
    untracked = [f for f in deduped if f not in tracked_set]

    chunks = []
    if tracked:
        diff_res = subprocess.run(
            ['git', '-C', str(src_root), 'diff', '--binary', '--no-ext-diff', '--full-index', base_sha, '--', *tracked],
            capture_output=True, env=env, check=True,
        )
        if diff_res.stdout:
            chunks.append(diff_res.stdout)
    for rel in untracked:
        full = src_root / rel
        if not full.exists() and not full.is_symlink():
            raise ValueError(f'file not found in base or working tree: {rel}')
        diff_res = subprocess.run(
            ['git', '-C', str(src_root), 'diff', '--no-index', '--binary', '--no-ext-diff', '--full-index', '--', '/dev/null', rel],
            capture_output=True, env=env,
        )
        if diff_res.returncode not in (0, 1):
            raise RuntimeError(diff_res.stderr.decode('utf-8', errors='replace').strip() or f'git diff --no-index failed for {rel}')
        if diff_res.stdout:
            chunks.append(diff_res.stdout)
    combined = b''.join(chunks)
    if not combined:
        raise ValueError('no changes found in specified files relative to base')
    return combined


def list_omitted_dirty_files(src_root, included_files):
    """List dirty tracked/untracked files in src_root that were not included in --files."""
    included = set(included_files)
    res = subprocess.run(
        ['git', '-C', str(src_root), 'status', '--porcelain=v1', '-z', '-uall'],
        capture_output=True, env=_git_env(), check=True,
    )
    tokens = res.stdout.decode('utf-8', errors='surrogateescape').split('\x00')
    omitted = set()
    i = 0
    while i < len(tokens):
        entry = tokens[i]
        i += 1
        if len(entry) < 4:
            continue
        code = entry[:2]
        path = entry[3:]
        if path and path not in included:
            omitted.add(path)
        if 'R' in code or 'C' in code:
            if i < len(tokens):
                old_path = tokens[i]
                i += 1
                if old_path and old_path not in included:
                    omitted.add(old_path)
    return sorted(omitted)


def requested_checks(args):
    """The checks that the flags of a submit command name."""
    checks = []
    if args.build:
        checks.append({'kind': 'build', 'filters': []})
    if args.native_tests:
        checks.append({'kind': 'native-tests', 'filters': list(args.native_tests)})
    elif args.full_native_tests:
        checks.append({'kind': 'native-tests', 'filters': []})
    if args.web_build:
        checks.append({'kind': 'web-build', 'filters': []})
    if args.web_tests:
        checks.append({'kind': 'web-tests', 'filters': list(args.web_tests)})
    if args.verification_tests:
        checks.append({'kind': 'verification-tests', 'filters': []})
    if not checks:
        raise ValueError(f'{args.action} requires at least one check flag (--build, --native-tests, --web-build, --web-tests, --verification-tests)')
    return checks


def apply_app_code_defaults(args, checks, paths):
    """`(app_code_paths, needs_live)`; app code adds a build to `checks` when none is named."""
    app_code = [f for f in paths if is_app_code(f)]
    if app_code and not any(c['kind'] in ('build', 'native-tests') for c in checks):
        checks.insert(0, {'kind': 'build', 'filters': []})
    return app_code, bool(args.needs_live or (app_code and not args.no_live))


def policy_fields(args):
    """The optional policy fields of a task, as the flags of a submit command give them."""
    fields = {}
    if args.scope_reason is not None:
        fields['scope_reason'] = args.scope_reason
    if args.allow_full_native_tests:
        fields['allow_full_native_tests'] = True
    if args.override_failure_cap:
        fields['override_failure_cap'] = True
    return fields


def app_code_fields(args, app_code):
    """What the response of a submit command says about app code."""
    fields = {'app_code': bool(app_code)}
    if app_code and not args.needs_live:
        fields['app_code_note'] = (
            '--no-live: no live check, but still install this batch and call request_app_restart once '
            '(exception: app code identical to the running, live-checked build, see scripts/verification-README.md).' if args.no_live else
            'needs_live defaulted to true because the files include app code (for example ' + app_code[0] + ').')
    return fields


def task_slug(title):
    return re.sub(r'[^a-z0-9]+', '-', title.lower()).strip('-')[:32] or 'task'


def handle_submit_files(queue, repo, state_dir, args, requester, directives, now):
    from verification_queue import TERMINAL, requester_key
    if args.commit_message is not None and not args.commit_message.strip():
        raise ValueError('--commit-message must be non-empty')
    src_root = validate_worktree(repo, args.worktree) if args.worktree else repo.resolve()
    refuse_pool_slot('submit-files', (src_root, Path.cwd()), solo=args.solo)
    rel_files = [validate_submit_file(src_root, raw) for raw in args.files]
    base_sha = subprocess.check_output(
        ['git', '-C', str(src_root), 'rev-parse', '--verify', args.base + '^{commit}'],
        text=True, env=_git_env(),
    ).strip()

    checks = requested_checks(args)
    full_native_scope_reason(checks, rel_files, args.allow_full_native_tests, args.scope_reason)
    web_checks = any(c['kind'] in WEB_CHECKS for c in checks)
    if web_checks:
        resolve_web_source(src_root, repo, submitted_web_lock(src_root, base_sha, rel_files))

    patch_bytes = generate_files_patch(src_root, base_sha, rel_files)
    patch_digest = hashlib.sha256(patch_bytes).hexdigest()
    omitted_dirty = list_omitted_dirty_files(src_root, rel_files)

    app_code, needs_live = apply_app_code_defaults(args, checks, rel_files)
    caller_key = requester_key(requester)
    previous_attempt = None
    deduplicated = False

    if args.id:
        task_id = args.id
        existing = queue.status(task_id)
        if existing is not None:
            existing_key = requester_key(queue.task_requester(task_id))
            if existing_key != caller_key:
                raise ValueError(f'task ID {task_id} already belongs to another requester')
            if existing['status'] in TERMINAL:
                raise ValueError(f'task ID {task_id} is already terminal ({existing["status"]}); omit --id or choose a new ID')
    else:
        base_id = f'{task_slug(args.title)}-{base_sha[:8]}-{patch_digest[:10]}'
        existing = queue.status(base_id)
        if existing is not None and requester_key(queue.task_requester(base_id)) != caller_key:
            owner_hash = hashlib.sha256((caller_key or 'manual').encode()).hexdigest()[:4]
            base_id = f'{base_id}-o{owner_hash}'
        attempt = 1
        while True:
            candidate = base_id if attempt == 1 else f'{base_id}-r{attempt}'
            existing = queue.status(candidate)
            if existing is None:
                task_id = candidate
                break
            existing_key = requester_key(queue.task_requester(candidate))
            if existing_key != caller_key:
                attempt += 1
                continue
            if existing['status'] not in TERMINAL:
                task_id = candidate
                deduplicated = True
                break
            previous_attempt = {
                'id': existing['id'],
                'status': existing['status'],
                'batch_id': existing['batch_id'],
            }
            attempt += 1
    if existing is None:
        queue.check_failure_cap(requester, base_sha, args.override_failure_cap, args.scope_reason)

    with tempfile.TemporaryDirectory(prefix='submit-files-') as tmp_dir:
        patch_path = Path(tmp_dir) / 'task.patch'
        patch_path.write_bytes(patch_bytes)
        task = {
            'id': task_id,
            'title': args.title,
            'base': base_sha,
            'patch': str(patch_path),
            'checks': checks,
            'needs_live': needs_live,
            'restrictions': {},
            'dependencies': list(args.dep or []),
        }
        task.update(policy_fields(args))
        if web_checks and args.worktree:
            task['web_source_root'] = str(src_root)
        if args.commit_message is not None:
            task['commit_message'] = args.commit_message.strip()
            task['train_eligible'] = needs_live and not args.solo
        if deduplicated:
            # Verify existing non-terminal task matches or bump if checks/restrictions differ.
            try:
                submitted = submit_task_object(queue, repo, state_dir, task, requester=requester)
            except ValueError as err:
                if 'different immutable input' not in str(err) or args.id:
                    raise
                deduplicated = False
                attempt = 2
                while True:
                    candidate = f'{base_id}-r{attempt}'
                    if queue.status(candidate) is None:
                        task['id'] = candidate
                        break
                    attempt += 1
                submitted = submit_task_object(queue, repo, state_dir, task, requester=requester)
        else:
            submitted = submit_task_object(queue, repo, state_dir, task, requester=requester)

    response = dict(submitted, omitted_dirty_files=omitted_dirty, **app_code_fields(args, app_code))
    if previous_attempt is not None:
        response['previous_attempt'] = previous_attempt
    if deduplicated:
        response['deduplicated'] = True
    if not args.run:
        emit(response)
        return 0
    code, run_payload = handle_run(queue, repo, state_dir, False, requester, directives, time.time(), emit_output=False)
    emit({'batch_id': (run_payload or {}).get('batch_id'), 'task': response, 'run': run_payload, 'omitted_dirty_files': omitted_dirty})
    return code


def validate_stack_commit(src_root, commit):
    """Apply the rules of submit-files to one commit of a stack. The commit is read from Git, not from the working tree."""
    from verification_snapshot import validate_path
    name = commit['commit'][:12]
    if not commit['message']:
        raise ValueError(f'commit {name} has no message')
    if 'co-authored-by:' in commit['message'].lower():
        raise ValueError(f'commit {name}: agent attribution (Co-Authored-By) is prohibited')
    added = []
    for old_mode, new_mode, path in commit['entries']:
        validate_path(path)
        refuse_private_path(path)
        if new_mode in ('120000', '160000'):
            raise ValueError(f"commit {name}: {'symlinks' if new_mode == '120000' else 'submodules'} cannot be submitted: {path}")
        if old_mode == '000000':
            added.append(path)
    if not added:
        return
    # --no-index: a file that was force-added is in the index, where check-ignore otherwise skips it.
    ignored = subprocess.run(['git', '-C', str(src_root), 'check-ignore', '--no-index', '-z', '--stdin'],
                             input=b'\0'.join(map(os.fsencode, added)) + b'\0', capture_output=True, env=_git_env())
    if ignored.returncode not in (0, 1):
        raise RuntimeError('git check-ignore failed: ' + ignored.stderr.decode(errors='replace').strip())
    if ignored.stdout:
        raise ValueError(f'commit {name}: gitignored file cannot be submitted: ' + os.fsdecode(ignored.stdout.split(b'\0')[0]))


def handle_submit_commits(queue, repo, state_dir, args, requester, directives):
    """Submit each commit of a linear range as its own task. The tasks form a chain, so one batch verifies them all."""
    from verification_queue import TERMINAL, requester_key
    from verification_snapshot import git, read_commit_stack
    src_root = validate_worktree(repo, args.worktree) if args.worktree else repo.resolve()
    refuse_pool_slot('submit-commits', (src_root, Path.cwd()), solo=args.solo)
    base_sha, tip_sha, commits = read_commit_stack(src_root, args.range)
    for commit in commits:
        validate_stack_commit(src_root, commit)
    if not args.allow_dirty and git(src_root, 'status', '--porcelain', '--untracked-files=no', env=_git_env()):
        raise ValueError(f'{src_root} has uncommitted changes to tracked files, which the range does not contain; '
                         'commit them or pass --allow-dirty')
    paths = sorted({path for commit in commits for *_, path in commit['entries']})
    checks = requested_checks(args)
    full_native_scope_reason(checks, paths, args.allow_full_native_tests, args.scope_reason)
    web_checks = any(c['kind'] in WEB_CHECKS for c in checks)
    if web_checks:
        resolve_web_source(src_root, repo, submitted_web_lock(src_root, tip_sha, []))
    app_code, needs_live = apply_app_code_defaults(args, checks, paths)
    shared = dict(policy_fields(args), base=base_sha, needs_live=needs_live, restrictions={})
    if web_checks and args.worktree:
        shared['web_source_root'] = str(src_root)

    # The IDs name every shared input, so a repeated command finds its own tasks and never different ones.
    identity = hashlib.sha256(canonical([tip_sha, checks, shared, fingerprint(repo), requester_key(requester)]).encode()).hexdigest()
    stack_id, attempt = f'{task_slug(args.title)}-{base_sha[:8]}-{identity[:10]}', 1
    while True:
        prefix = stack_id if attempt == 1 else f'{stack_id}-r{attempt}'
        task_ids = [f'{prefix}-{number:03d}' for number in range(1, len(commits) + 1)]
        existing = [queue.status(task_id) for task_id in task_ids]
        if not any(task and task['status'] in TERMINAL for task in existing):
            break
        attempt += 1
    if not all(existing):
        queue.check_failure_cap(requester, base_sha, args.override_failure_cap, args.scope_reason)

    submitted = []
    with tempfile.TemporaryDirectory(prefix='submit-commits-') as tmp_dir:
        patch_path = Path(tmp_dir) / 'task.patch'
        try:
            for index, (task_id, commit) in enumerate(zip(task_ids, commits)):
                patch_path.write_bytes(commit['patch'])
                task = dict(shared, id=task_id, title=commit['message'].splitlines()[0], patch=str(patch_path), checks=list(checks),
                            dependencies=task_ids[index - 1:index] if index else [], commit_message=commit['message'], train_eligible=False)
                submitted.append(submit_task_object(queue, repo, state_dir, task, requester=requester, policy_paths=paths))
        except BaseException:
            # A part of the stack must not be verified and published on its own.
            for task_id, old in zip(task_ids, existing):
                if old is None and queue.status(task_id):
                    try:
                        queue.cancel(task_id, reason='the rest of the commit stack was not submitted')
                    except ValueError:
                        pass  # Another process already runs it.
            raise

    response = dict(app_code_fields(args, app_code), base=base_sha, tip=tip_sha, checks=submitted[0]['spec']['checks'], needs_live=needs_live,
                    tasks=[{'id': task['id'], 'status': task['status'], 'commit': commit['commit'], 'title': task['spec']['title']}
                           for task, commit in zip(submitted, commits)],
                    omitted_dirty_files=list_omitted_dirty_files(src_root, []))
    if all(existing):
        response['deduplicated'] = True
    if not args.run:
        emit(response)
        return 0
    code, run_payload = handle_run(queue, repo, state_dir, False, requester, directives, time.time(), emit_output=False)
    emit({'batch_id': (run_payload or {}).get('batch_id'), 'stack': response, 'run': run_payload})
    return code


def add_check_flags(command):
    """The check, policy and live flags that submit-files and submit-commits share."""
    command.add_argument('--build', action='store_true')
    command.add_argument('--native-tests', nargs='+', action='extend', default=[])
    command.add_argument('--full-native-tests', action='store_true',
                    help='run every native test; refused unless the change includes build/toolchain inputs')
    command.add_argument('--allow-full-native-tests', action='store_true',
                    help='permit --full-native-tests for other changes; requires --scope-reason')
    command.add_argument('--web-build', action='store_true')
    command.add_argument('--web-tests', nargs='+', action='extend', default=[], metavar='FILE', help='src/...test.ts(x) files, or `all`')
    command.add_argument('--verification-tests', action='store_true')
    command.add_argument('--scope-reason', default=None)
    command.add_argument('--override-failure-cap', action='store_true',
                    help='submit after 2 consecutive failed batches on the same base; requires --scope-reason')
    live_choice = command.add_mutually_exclusive_group()
    live_choice.add_argument('--needs-live', action='store_true', help='require a live check; the default when the change includes app code')
    live_choice.add_argument('--no-live', action='store_true',
                             help='app code without a live check: only when the running app cannot show the change; install and restart still apply')
    command.add_argument('--run', action='store_true')


def add_batch_target(command):
    command.add_argument('batch_id', nargs='?', default=None)
    command.add_argument('--latest', action='store_true', help='the newest batch of this chat that is ready for this command, instead of BATCH_ID')


# The batch states that each command with `--latest` accepts.
LATEST_STATUSES = {'install': ('awaiting_live', 'verified', 'published'), 'confirm-live': ('awaiting_live',), 'publish': ('verified',)}


def resolve_batch_id(queue, action, batch_id, latest, requester, now):
    """BATCH_ID as given, or for `--latest` the newest fitting batch that the caller submitted or holds in the release slot."""
    if latest == (batch_id is not None):
        raise ValueError(f'{action} takes either BATCH_ID or --latest')
    if not latest:
        return batch_id
    slot = queue.release_slot(now)
    held = slot['batch_id'] if queue._same_owner(slot, requester) else None

    def is_callers(task_id):
        owner = queue.task_requester(task_id)
        return shares_session(owner, requester) if requester else owner is None

    for batch in reversed(queue.projection(now=now)['batches']):
        if batch['status'] in LATEST_STATUSES[action] and (
                batch['id'] == held or any(map(is_callers, queue.batch(batch['id'])['spec'].get('task_ids', [])))):
            return batch['id']
    raise ValueError(f"{action} --latest: this chat has no batch with the status {' or '.join(LATEST_STATUSES[action])}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state-dir', type=Path, default=ROOT / '.build/verification')
    parser.add_argument('--repo', type=Path, default=ROOT)
    subs = parser.add_subparsers(dest='action', required=True)
    submit = subs.add_parser('submit')
    submit.add_argument('manifest', type=Path, help='JSON task with id, base, checks and explicit patch path')
    sf = subs.add_parser('submit-files', help='generate an index-free patch from explicit files and submit a task')
    sf.add_argument('--title', required=True)
    sf.add_argument('--files', nargs='+', required=True)
    sf.add_argument('--base', default='HEAD')
    sf.add_argument('--worktree', type=Path, default=None)
    sf.add_argument('--id', default=None)
    add_check_flags(sf)
    sf.add_argument('--dep', action='append', default=[])
    sf.add_argument('--commit-message', default=None,
                    help='message of the published commit; with a live check the task then rides a train with tasks of other chats')
    sf.add_argument('--solo', action='store_true', help='do not join a train; verify and publish this task on its own')
    sc = subs.add_parser('submit-commits', help='submit each commit of a linear range as its own task; one batch verifies all of them')
    sc.add_argument('--range', required=True, metavar='BASE..TIP')
    sc.add_argument('--worktree', type=Path, default=None, help='checkout that resolves the range, for example its HEAD')
    sc.add_argument('--title', default='commits', help='name of the stack in its task IDs; each task takes its title from its commit')
    sc.add_argument('--allow-dirty', action='store_true', help='submit although tracked files have uncommitted changes, which stay out')
    sc.add_argument('--solo', action='store_true', help='allow submitting from a warm worktree pool slot instead of calling park_branch')
    add_check_flags(sc)
    status_cmd = subs.add_parser('status')
    status_cmd.add_argument('--full', action='store_true', help='print the full projection without compact trimming')
    status_cmd.add_argument('--batch', dest='batch_id', default=None, help='inspect one batch by ID')
    status_cmd.add_argument('--task', dest='task_id', default=None, help='inspect one task by ID')
    subs.add_parser('plan')
    claim_help = 'also take over the release slot of a chat that is confirmed idle; an expired slot needs no flag'
    wait_cmd = subs.add_parser('wait', help='acquire the release slot or enqueue in the FIFO waitlist')
    wait_cmd.add_argument('--title', default='Verification task')
    wait_cmd.add_argument('--non-live', action='store_true', help='wait only for a pending app restart, without acquiring the release slot')
    wait_cmd.add_argument('--worktree', type=Path, default=None, help='worktree path whose HEAD is checked against origin/main')
    wait_cmd.add_argument('--fetch', action='store_true', help='fetch origin main (15s timeout, non-fatal) after acquiring the slot')
    wait_cmd.add_argument('--claim-expired', action='store_true', help=claim_help)
    rel_cmd = subs.add_parser('release-slot', help='release the active release slot')
    rel_cmd.add_argument('batch_id', nargs='?', default=None, help='release only while this batch holds the slot; the batch stays usable')
    rel_cmd.add_argument('--force', action='store_true', help='force release another holder and block its awaiting_live tasks')
    rel_cmd.add_argument('--reason', default='Released via CLI')
    rel_cmd.add_argument('--claim-expired', action='store_true', help=claim_help)
    for name, text in (('claim-autonomous-restart', 'take the slot for a build that the Switchboard app installs by itself'),
                       ('renew-slot', 'extend the slot that the batch holds')):
        slot_cmd = subs.add_parser(name, help=text)
        slot_cmd.add_argument('batch_id')
        slot_cmd.add_argument('--ttl', type=float, default=INSTALL_LEASE_LIMIT_SECONDS, help='seconds until the slot expires (default: 900)')
    deq_cmd = subs.add_parser('dequeue', help='remove a waitlist entry by ID or current chat session')
    deq_cmd.add_argument('entry_id', nargs='?')
    run = subs.add_parser('run', help='run compatible batches; never publish/restart')
    run.add_argument('--drain', action='store_true')
    run.add_argument('--batch', dest='unexpected_batch', default=None, help=argparse.SUPPRESS)
    run.add_argument('unexpected_positional', nargs='?', default=None, help=argparse.SUPPRESS)
    train_cmd = subs.add_parser('train-run', help='verify queued tasks of several chats as one train, or continue an interrupted train')
    train_cmd.add_argument('--train-id', default=None, help='continue this train (default: the oldest unfinished one, else a new one)')
    train_cmd.add_argument('--no-debounce', action='store_true', help='start now, without waiting for tasks of other busy chats')
    train_cmd.add_argument('--reclaim-reason', default=None, help='recorded when this command takes the train over from another leader')
    train_status = subs.add_parser('train-status', help='show one train, or the active and recent trains')
    train_status.add_argument('train_id', nargs='?', default=None)
    reclaim_cmd = subs.add_parser('reclaim-train-leader', help='become the leader of a train whose leader is gone')
    reclaim_cmd.add_argument('train_id')
    reclaim_cmd.add_argument('--reason', required=True)
    mark_cmd = subs.add_parser('mark-train-state', help='end a train by hand, or send it back to a new combined check')
    mark_cmd.add_argument('train_id')
    mark_cmd.add_argument('--state', required=True, choices=sorted(TRAIN_MARKABLE))
    mark_cmd.add_argument('--detail', default=None)
    live = subs.add_parser('confirm-live')
    add_batch_target(live)
    live.add_argument('evidence', nargs='?', type=Path, default=None)
    live.add_argument('--check', '--note', dest='checks', action='append', default=[], help='observed live verification check (repeatable)')
    live.add_argument('--verified-by', default=None, help='verifier identifier (defaults to current chat requester)')
    live.add_argument('--pid', type=int, default=None, help='explicit Switchboard PID override')
    live.add_argument('--claim-expired', action='store_true', help=claim_help)
    live.add_argument('--all-participants', action='store_true', help='train leader only: confirm for every chat of the train')
    failed_live = subs.add_parser('fail-live', help='record an observed live failure and release the install hold')
    failed_live.add_argument('batch_id')
    failed_live.add_argument('--reason', required=True)
    cancel = subs.add_parser('cancel')
    cancel.add_argument('target_id', metavar='TASK_OR_BATCH_ID')
    cancel.add_argument('--reason', default=None, help='optional cancellation note')
    install = subs.add_parser('install')
    add_batch_target(install)
    install.add_argument('--take-over', action='store_true',
                         help='install even while another batch holds the installed bundle; only with the user')
    install.add_argument('--claim-expired', action='store_true', help=claim_help)
    install.add_argument('--solo', action='store_true', help='allow installing from a warm worktree pool slot without request_app_restart')
    publish = subs.add_parser('publish')
    add_batch_target(publish)
    publish.add_argument('messages', nargs='?', type=Path, default=None, help='JSON map of task IDs to commit messages; default: the messages stored at submission')
    publish.add_argument('--message', default=None, help='single-task commit message (alternative to messages.json)')
    publish.add_argument('--expected-remote-base', required=True)
    publish.add_argument('--branch', default='main')
    publish.add_argument('--claim-expired', action='store_true', help=claim_help)
    reconcile = subs.add_parser('reconcile')
    reconcile.add_argument('batch_id')
    reconcile.add_argument('--claim-expired', action='store_true', help=claim_help)
    sync_local = subs.add_parser('sync-local', help='diagnose or safely fast-forward local branch after a blocked local sync')
    sync_local.add_argument('--branch', default='main')
    sync_local.add_argument('--target', default=None, help='target commit or ref (default: origin/<branch>)')
    sync_local.add_argument('--dry-run', action='store_true', help='report what would sync or block without changing the checkout')
    sync_local.add_argument('--prune-stale-fragments', action='store_true',
                            help='remove untracked changelog.d/*.md files whose bullets are already in target CHANGELOG.md')
    subs.add_parser('recover', help='mark interrupted work uncertain; never retry')
    prune_cmd = subs.add_parser('prune', help='prune old terminal batch artifacts and logs')
    prune_cmd.add_argument('--keep', type=int, default=20, help='keep up to N newest terminal batches (default: 20)')
    prune_cmd.add_argument('--max-age-days', type=float, default=7.0, help='prune terminal batches older than D days (default: 7)')
    prune_cmd.add_argument('--dry-run', action='store_true', help='report what would be pruned without deleting')
    args = parser.parse_args()
    from verification_queue import VerificationQueue, capture_requester, read_host_directives
    queue = VerificationQueue(args.state_dir)
    requester = capture_requester()
    now = time.time()
    directives = read_host_directives(args.state_dir, now=now)
    try:
        if args.action in LATEST_STATUSES:
            args.batch_id = resolve_batch_id(queue, args.action, args.batch_id, args.latest, requester, now)
        if args.action == 'submit':
            task = json.loads(args.manifest.read_text())
            patch = Path(task['patch'])
            if not patch.is_absolute():
                patch = args.manifest.resolve().parent / patch
            task['patch'] = str(patch)
            emit(submit_task_object(queue, args.repo, args.state_dir, task, requester=requester))
        elif args.action == 'submit-files':
            code = handle_submit_files(queue, args.repo, args.state_dir, args, requester, directives, now)
            if code:
                sys.exit(code)
        elif args.action == 'submit-commits':
            code = handle_submit_commits(queue, args.repo, args.state_dir, args, requester, directives)
            if code:
                sys.exit(code)
        elif args.action == 'status':
            queue.reconcile_directives(directives, now=now)
            lease = lease_view(queue, now)
            if args.batch_id is not None:
                emit(batch_detail_output(queue, args.batch_id, now=now, install_lease=lease))
            elif args.task_id is not None:
                emit(task_detail_output(queue, args.task_id, now=now, install_lease=lease))
            elif args.full:
                emit(dict(
                    queue.projection(now=now),
                    install_lease=lease,
                    observer_active=bool(directives and directives.get('_observer_active')),
                    restart_pending=bool(directives and directives.get('_restart_pending')),
                ))
            else:
                emit(compact_status_output(queue, now=now, requester=requester, directives=directives, install_lease=lease))
        elif args.action == 'plan':
            queue.reconcile_directives(directives, now=now)
            emit(queue.plan_batch(caller_requester=requester))
        elif args.action == 'wait':
            code = handle_wait(queue, args.repo, args.title, args.non_live, requester, directives, now, worktree=args.worktree, fetch=args.fetch,
                               claim_expired=args.claim_expired)
            if code:
                sys.exit(code)
        elif args.action == 'release-slot' and args.batch_id is not None:
            if args.force or args.claim_expired:
                raise ValueError('release-slot BATCH_ID takes neither --force nor --claim-expired')
            emit(queue.release_slot_for_batch(args.batch_id, requester=requester, reason=args.reason, now=now, directives=directives))
        elif args.action == 'claim-autonomous-restart':
            emit(queue.claim_autonomous_restart(args.batch_id, ttl=args.ttl, requester=requester, now=now, directives=directives))
        elif args.action == 'renew-slot':
            emit(queue.renew_slot(args.batch_id, ttl=args.ttl, requester=requester, now=now, directives=directives))
        elif args.action == 'release-slot':
            emit(queue.release_slot_cmd(requester=requester, force=args.force, reason=args.reason, now=now, directives=directives,
                                        claim_expired=args.claim_expired))
        elif args.action == 'dequeue':
            emit(queue.dequeue_waitlist(entry_id=args.entry_id, requester=requester, now=now, directives=directives))
        elif args.action == 'cancel':
            queue.reconcile_directives(directives, now=now)
            emit(cancel_target(queue, args.target_id, args.reason, now))
        elif args.action == 'recover':
            queue.reconcile_directives(directives, now=now)
            emit(queue.recover())
        elif args.action == 'prune':
            emit(queue.prune_batches(keep_recent=args.keep, max_age_days=args.max_age_days, now=now, dry_run=args.dry_run))
        elif args.action == 'install':
            emit(install_batch(queue, args.repo, args.state_dir, args.batch_id, take_over=args.take_over, requester=requester, directives=directives,
                               claim_expired=args.claim_expired, allow_pool_slot=args.solo))
        elif args.action == 'train-run':
            code, _ = handle_train_run(queue, args.repo, args.state_dir, requester, directives, train_id=args.train_id,
                                       no_debounce=args.no_debounce, reclaim_reason=args.reclaim_reason)
            if code:
                sys.exit(code)
        elif args.action == 'train-status':
            if args.train_id is None:
                emit({k: queue.projection(now=now)[k] for k in ('active_train', 'train_runs', 'base_health')})
            else:
                train = queue.train(args.train_id)
                if train is None:
                    raise ValueError('unknown train: ' + args.train_id)
                emit(train)
        elif args.action == 'reclaim-train-leader':
            # This command ends at once, so no process leads the train until its new leader calls train-run.
            emit(queue.reclaim_train_leader(args.train_id, requester, args.reason, now=now, directives=directives))
        elif args.action == 'mark-train-state':
            emit(queue.mark_train_state(args.train_id, args.state, detail=args.detail, requester=requester, now=now))
        elif args.action == 'publish':
            published = publish_batch(queue, args.repo, args.state_dir, args.batch_id, args.messages, args.expected_remote_base, args.branch, requester=requester, directives=directives, message=args.message,
                                      claim_expired=args.claim_expired)
            try:
                queue.prune_batches(now=time.time())
            except Exception:
                pass
            emit(dict(published, batch_id=args.batch_id))
            if published['state'] in ('publish_conflict', 'escalated'):
                sys.exit(1)
        elif args.action == 'reconcile':
            from verification_snapshot import reconcile_publication
            with queue.executor():
                # An escalated train has already released its slot.
                queue.check_slot_ownership(args.batch_id, requester=requester, now=now, directives=directives, require_slot_for_live=False,
                                           claim_expired=args.claim_expired)
                result = reconcile_publication(args.repo, args.state_dir / 'batches' / args.batch_id / 'publication-attempt.json')
                result = settle_train_publication(queue, queue.train_for_batch(args.batch_id), result)
                if result['state'] == 'published':
                    batch = queue.batch(args.batch_id)
                    commits = {c['id']: c['commit'] for c in result['plan']['commits']}
                    for task_id in batch['spec']['task_ids']:
                        if queue.status(task_id)['status'] == 'verified':
                            queue.transition(task_id, 'published', 'Publication confirmed from remote tip', commit=commits.get(task_id))
                    queue.complete_slot_for_batch(args.batch_id, now=time.time())
                    _apply_local_sync_note(result, result['plan']['target_ref'].removeprefix('refs/heads/'))
                    report_installed_app(args.repo, args.state_dir, args.batch_id, result)
                elif result['state'] != 'publish_conflict':
                    queue.advance_slot_stage(args.batch_id, 'publishing', now=time.time(), requester=requester)
                emit(dict(result, batch_id=args.batch_id))
        elif args.action == 'sync-local':
            from verification_snapshot import sync_local_branch_safe
            result = sync_local_branch_safe(
                args.repo,
                target_ref=args.target,
                branch=args.branch,
                dry_run=args.dry_run,
                prune_stale_fragments=args.prune_stale_fragments,
            )
            emit(result)
            if result.get('state') == 'blocked':
                print(f"verify-project: {result.get('reason') or 'local sync blocked'}", file=sys.stderr)
                if result.get('next'):
                    print(result['next'], file=sys.stderr)
                sys.exit(1)
        elif args.action == 'fail-live':
            emit(fail_live(queue, args.batch_id, args.reason, requester=requester, directives=directives))
        elif args.action == 'confirm-live':
            emit(confirm_live(queue, args.state_dir, args.batch_id, args.evidence, requester=requester, directives=directives,
                              repo=args.repo, checks=args.checks, verified_by=args.verified_by, pid=args.pid, claim_expired=args.claim_expired,
                              all_participants=args.all_participants))
        else:
            if args.unexpected_batch or args.unexpected_positional:
                raise ValueError('`run` drains ready batches and takes no batch ID; run `python3 scripts/verify-project.py run` (or `--drain`).')
            code = handle_run(queue, args.repo, args.state_dir, args.drain, requester, directives, now)
            if code:
                sys.exit(code)
    finally:
        queue.close()


def cancel_target(queue, target_id, reason, now):
    """Cancel a task, or a whole batch when no task has this ID."""
    if queue.status(target_id) is None:
        if queue.batch(target_id) is None:
            raise CancelRefused({'state': 'not_found', 'id': target_id, 'reason': f'no task or batch has the ID {target_id}'})
        return queue.cancel_batch(target_id, reason=reason, now=now)
    cancelled = queue.cancel(target_id, reason=reason)
    if cancelled['batch_id']:
        batch = queue.batch(cancelled['batch_id'])
        if batch and batch['status'] == 'cancelled':
            queue.complete_slot_for_batch(batch['id'], now=now)
    return cancelled


def handle_wait(queue, repo, title, non_live, requester, directives, now, worktree=None, fetch=False, claim_expired=False):
    observer_active = bool(directives and directives.get('_observer_active'))
    restart_pending = bool(directives and directives.get('_restart_pending'))
    target_dir = validate_worktree(repo, worktree) if worktree is not None else repo
    # Recover any dead building batch before evaluating slot ownership.
    slot_before = queue.release_slot(now)
    if slot_before and slot_before['stage'] == 'building':
        try:
            queue.recover()
        except RuntimeError:
            pass
    if non_live:
        if restart_pending:
            if observer_active and requester:
                entry, pos = queue.enqueue_waitlist(requester, title, kind='non_live', now=now, directives=directives)
                emit({'state': 'queued_non_live', 'position': pos, 'entry': entry})
                print('Restart is pending. You are queued for wake-up after restart; end this turn without timers.', file=sys.stderr, flush=True)
                return 0
            emit({'state': 'deferred_no_observer', 'reason': 'app restart is pending and queue observer is unavailable'})
            return 2
        if requester:
            queue.dequeue_waitlist(requester=requester, now=now, directives=directives)
        emit({'state': 'ready'})
        return 0
    if restart_pending:
        if observer_active and requester:
            entry, pos = queue.enqueue_waitlist(requester, title, kind='live', now=now, directives=directives)
            emit({'state': 'queued', 'position': pos, 'entry': entry, 'holder': queue.release_slot(now), 'restart_pending': True})
            print(f'App restart is pending. Queued at position {pos}; end this turn without timers and wait for Switchboard to wake you.', file=sys.stderr, flush=True)
            return 0
        emit({'state': 'deferred_no_observer', 'reason': 'app restart is pending and queue observer is unavailable', 'holder': queue.release_slot(now)})
        return 2
    result = queue.acquire_slot(requester, title, now=now, directives=directives, allow_enqueue=observer_active,
                                claim_expired=claim_expired)
    if result['state'] == 'acquired':
        if fetch:
            try:
                fetched = subprocess.run(
                    ['git', 'fetch', 'origin', 'main'],
                    cwd=str(repo),
                    capture_output=True, text=True, timeout=WAIT_FETCH_TIMEOUT_SECONDS,
                )
                if fetched.returncode != 0:
                    err = (fetched.stderr or fetched.stdout or f'git fetch returned {fetched.returncode}').strip()
                    result['fetch_error'] = err
                    print(f'wait: non-fatal fetch error: {err}', file=sys.stderr, flush=True)
            except (subprocess.TimeoutExpired, OSError) as err:
                result['fetch_error'] = str(err)
                print(f'wait: non-fatal fetch error: {err}', file=sys.stderr, flush=True)
        head = subprocess.check_output(['git', '-C', str(target_dir), 'rev-parse', 'HEAD'], text=True, env=_git_env()).strip()
        origin_sha = _origin_main_sha(repo)
        behind = None
        if origin_sha:
            rev_count = subprocess.run(
                ['git', '-C', str(target_dir), 'rev-list', '--count', f'HEAD..{origin_sha}'],
                capture_output=True, text=True, env=_git_env(),
            )
            if rev_count.returncode == 0 and rev_count.stdout.strip().isdigit():
                behind = int(rev_count.stdout.strip())
        result['head'] = head
        result['origin_main_sha'] = origin_sha
        result['head_matches_origin_main'] = bool(origin_sha and head == origin_sha)
        result['behind_origin_main'] = behind
        if worktree is not None:
            result['worktree'] = str(target_dir)
        emit(result)
        return 0
    if result['state'] == 'queued':
        emit(result)
        print(f"Release slot is held by {result['holder']['holder_title']} ({result['holder']['stage']}). Queued at position {result['position']}; end this turn without timers and wait for Switchboard to wake you.", file=sys.stderr, flush=True)
        return 0
    emit({'state': 'deferred_no_observer', 'reason': 'release slot is held and Switchboard queue observer is not active', 'holder': result.get('holder')})
    return 2


def handle_run(queue, repo, state_dir, drain, requester, directives, now, emit_output=True):
    def out(value):
        if emit_output:
            emit(value)
        return value
    observer_active = bool(directives and directives.get('_observer_active'))
    restart_pending = bool(directives and directives.get('_restart_pending'))
    queue.reconcile_directives(directives, now=now)
    if any(t['status'] == 'base_broken' for t in queue.status()):
        queue.requeue_base_broken(head_commit(repo))
    # Inspect queued tasks for this caller to know if live verification is requested.
    caller_tasks = [t for t in queue.status() if t['status'] in ('queued', 'planned')]
    has_live = any(t['spec'].get('needs_live') for t in caller_tasks if requester is None or queue.task_requester(t['id']) in (None, requester))
    if restart_pending:
        kind = 'live' if has_live else 'non_live'
        if observer_active and requester:
            title = next((t['spec'].get('title') or t['id'] for t in caller_tasks), 'Verification task')
            entry, pos = queue.enqueue_waitlist(requester, title, kind=kind, now=now)
            payload = out({'state': 'queued_for_restart', 'kind': kind, 'position': pos, 'entry': entry})
            print('App restart is pending. Queued for wake-up after restart; end this turn without timers.', file=sys.stderr, flush=True)
            return 2 if emit_output else (2, payload)
        payload = out({'state': 'deferred_restart_pending', 'reason': 'app restart is pending'})
        return 2 if emit_output else (2, payload)
    if any(t['train_eligible'] and (requester is None or queue.task_requester(t['id']) in (None, requester)) for t in caller_tasks):
        code, payload = handle_train_run(queue, repo, state_dir, requester, directives, emit_output=emit_output)
        return code if emit_output else (code, payload)
    allow_live = True
    if has_live:
        title = next((t['spec'].get('title') or t['id'] for t in caller_tasks if t['spec'].get('needs_live')), 'Verification task')
        acq = queue.acquire_slot(requester, title, now=now, directives=directives, allow_enqueue=observer_active, stage='building')
        if acq['state'] == 'queued':
            payload = out({'state': 'queued_for_slot', 'position': acq['position'], 'entry': acq['entry'], 'holder': acq['holder']})
            print(f"Release slot is held by {acq['holder']['holder_title']} ({acq['holder']['stage']}). Queued at position {acq['position']}; end this turn without timers and wait for Switchboard to wake you.", file=sys.stderr, flush=True)
            return 2 if emit_output else (2, payload)
        if acq['state'] == 'busy':
            payload = out({'state': 'deferred_no_observer', 'reason': 'release slot is held and Switchboard queue observer is not active', 'holder': acq.get('holder')})
            return 2 if emit_output else (2, payload)
    else:
        slot = queue.release_slot(now)
        if slot is not None and not queue._same_owner(slot, requester):
            allow_live = False
    runner = make_runner(repo, state_dir, queue)
    last_result = None
    while True:
        result = queue.execute_next(runner, resolve_identity=runner.resolve_identity, caller_requester=requester, allow_live=allow_live)
        if result and result['spec'].get('needs_live'):
            finished_now = time.time()
            if result['status'] == 'awaiting_live':
                queue.advance_slot_stage(result['id'], 'awaiting_install', now=finished_now, requester=requester)
            elif result['status'] in ('failed', 'conflict', 'interrupted'):
                queue.advance_slot_stage(result['id'], 'fixing', now=finished_now, requester=requester)
            elif result['status'] == 'planned':
                queue.advance_slot_stage(result['id'], 'preparing', now=finished_now, requester=requester)
        last_result = out(result and dict(result, batch_id=result['id']))
        if not drain or result is None or result['status'] not in ('verified', 'awaiting_live'):
            break
    try:
        queue.prune_batches(now=time.time())
    except Exception:
        pass
    return 0 if emit_output else (0, last_result)


def dependency_tasks(queue, ids):
    ordered, seen = [], set()
    def visit(task_id):
        if task_id in seen:
            return
        seen.add(task_id)
        row = queue.status(task_id)
        if row is None:
            raise ValueError('unknown dependency: ' + task_id)
        task = row['spec']
        for ancestor in task.get('dependencies', []):
            visit(ancestor)
        ordered.append(task)
    for task_id in ids:
        visit(task_id)
    return ordered


def fail_live(queue, batch_id, reason, requester=None, directives=None):
    """Record an observed failure, never infer success from a restart or an idle chat."""
    if not reason.strip():
        raise ValueError('live failure requires a nonempty reason')
    with queue.executor():
        now = time.time()
        queue.check_slot_ownership(batch_id, requester=requester, now=now, directives=directives)
        batch = queue.batch(batch_id)
        if not batch or batch['status'] != 'awaiting_live':
            raise ValueError('batch is not awaiting live verification')
        for task_id in batch['spec']['task_ids']:
            if queue.status(task_id)['status'] == 'awaiting_live':
                queue.transition(task_id, 'blocked', 'Live verification failed: ' + reason.strip())
        queue.complete_slot_for_batch(batch_id, now=now)
        return _compact_batch_result(queue, batch_id, now, reason=reason.strip())


def find_running_pids(executable_path):
    """Find all running PIDs whose executable realpath matches executable_path via libproc."""
    target = os.path.realpath(executable_path)
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
    count = libproc.proc_listallpids(None, 0)
    if count <= 0:
        raise OSError('process list unavailable')
    pids = (ctypes.c_int * (count + 256))()
    count = libproc.proc_listallpids(pids, ctypes.sizeof(pids))
    if count <= 0:
        raise OSError('process list unavailable')
    matched = []
    for pid in pids[:count]:
        if pid <= 0:
            continue
        buffer = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(pid, buffer, len(buffer)) > 0:
            if os.path.realpath(buffer.value.decode()) == target:
                matched.append(int(pid))
    return sorted(set(matched))


def _format_requester_verifier(requester):
    if not isinstance(requester, dict) or not requester:
        return None
    for key in ('antigravityConversation', 'claudeSession', 'codexThread'):
        val = requester.get(key)
        if isinstance(val, str) and val.strip():
            return f'{key}:{val.strip()}'
    return None


def confirm_live(queue, state_dir, batch_id, evidence_path=None, requester=None, directives=None,
                 *, repo=None, checks=None, verified_by=None, pid=None, claim_expired=False, all_participants=False):
    with queue.executor():
        now = time.time()
        if all_participants and queue.train_for_batch(batch_id) is None:
            raise ValueError('--all-participants is only for a train batch')
        queue.check_slot_ownership(batch_id, requester=requester, now=now, directives=directives, claim_expired=claim_expired)
        assembled = None
        if evidence_path is not None:
            if checks or pid is not None:
                raise ValueError('pass either evidence.json or --check/--pid flags, not both')
        else:
            clean_checks = [c.strip() for c in (checks or []) if isinstance(c, str) and c.strip()]
            if not clean_checks:
                raise ValueError('confirm-live without evidence.json requires at least one non-empty --check')
            verifier = (verified_by.strip() if isinstance(verified_by, str) and verified_by.strip() else None) or _format_requester_verifier(requester)
            if not verifier:
                raise ValueError('confirm-live without evidence.json requires --verified-by or an active chat requester')
            if directives and directives.get('_restart_pending'):
                raise ValueError('cannot confirm live verification while app restart is still pending')
            lease = queue.install_lease(now)
            if lease is None or lease['batch_id'] != batch_id or not lease['active']:
                raise ValueError('cannot auto-assemble live evidence: batch does not hold the active install lease')
            base_repo = repo if repo is not None else ROOT
            running_executable = (Path(base_repo) / f'build/{BUNDLE_EXECUTABLE}').resolve(strict=True)
            if pid is None:
                pids = find_running_pids(running_executable)
                if not pids:
                    raise ValueError(f'no running Switchboard process found for {running_executable}')
                if len(pids) > 1:
                    raise ValueError(f'multiple running Switchboard processes found ({pids}); pass --pid explicitly')
                resolved_pid = pids[0]
            else:
                resolved_pid = int(pid)
            _, started_at = process_identity(resolved_pid)
            if started_at < int(lease['installed_at']):
                raise ValueError('running process predates install lease (app has not restarted yet)')
            manifest = json.loads((state_dir / 'batches' / batch_id / 'snapshot/manifest.json').read_text())
            executable = state_dir / 'batches' / batch_id / f'artifact/{BUNDLE_EXECUTABLE}'
            assembled = {
                'snapshot_digest': manifest['digest'],
                'executable_sha256': digest(executable),
                'running_executable': str(running_executable),
                'pid': resolved_pid,
                'verified_by': verifier,
                'checks': clean_checks,
                'evidence_source': 'cli_auto_assembled',
                'install_lease_at': lease['installed_at'],
            }
        result = _confirm_live(queue, state_dir, batch_id, evidence_path, evidence_data=assembled, repo=repo, now=now,
                               requester=requester, all_participants=all_participants)
        if result.get('pending_participants'):
            return result
        batch = queue.batch(batch_id)
        if batch and batch['spec']['restrictions'].get('allow_publish') is False:
            queue.complete_slot_for_batch(batch_id, now=now)
        else:
            queue.advance_slot_stage(batch_id, 'publishing', now=now, requester=requester)
        result['release_slot'] = queue.release_slot(now)
        result['install_lease'] = lease_view(queue, now)
        return result


def _confirm_live(queue, state_dir, batch_id, evidence_path=None, *, evidence_data=None, repo=None, now=None, requester=None,
                  all_participants=False):
    now = time.time() if now is None else float(now)
    batch = queue.batch(batch_id)
    if not batch or batch['status'] != 'awaiting_live':
        raise ValueError('batch is not awaiting live verification')
    evidence = dict(evidence_data) if evidence_data is not None else json.loads(evidence_path.read_text())
    manifest = json.loads((state_dir / 'batches' / batch_id / 'snapshot/manifest.json').read_text())
    executable = state_dir / 'batches' / batch_id / f'artifact/{BUNDLE_EXECUTABLE}'
    archived = json.loads((executable.parents[3] / 'identity.json').read_text())
    from verification_snapshot import bundle_digest, verify_build_info
    verify_build_info(executable.parents[2], manifest)
    if digest(executable) != archived['executable_sha256'] or archived['tree'] != manifest['tree'] or bundle_digest(executable.parents[2]) != archived['bundle_sha256']:
        raise ValueError('archived artifact identity changed')
    if evidence.get('snapshot_digest') != manifest['digest'] or evidence.get('executable_sha256') != digest(executable):
        raise ValueError('live evidence does not match exact built artifact')
    running = Path(evidence['running_executable']).resolve(strict=True)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(running.parents[2])], check=True)
    if bundle_digest(running.parents[2]) != archived['bundle_sha256'] or digest(running) != digest(executable) or not evidence.get('checks') or not evidence.get('verified_by'):
        raise ValueError('live evidence needs matching running artifact, checks and verifier')
    pid = int(evidence['pid'])
    process, started = process_identity(pid)
    if Path(process).resolve() != running:
        raise ValueError('process does not run the evidenced executable')
    # Require process launch after the verified artifact (whole seconds, as `ps -o lstart` reported).
    if started < int(executable.stat().st_mtime):
        raise ValueError('running process predates built artifact')
    train = queue.train_for_batch(batch_id)
    if train:
        pending = queue.confirm_participant(train['id'], requester, {k: evidence[k] for k in ('checks', 'verified_by', 'pid')},
                                            everyone=all_participants, now=now)
        if pending:
            return _compact_batch_result(queue, batch_id, now, state='partially_confirmed', pending_participants=pending)
        evidence['participant_confirmations'] = queue.train(train['id'])['participant_confirmations']
    destination = state_dir / 'batches' / batch_id / 'live-evidence.json'
    destination.write_text(json.dumps(evidence, indent=2))
    for task_id in batch['spec']['task_ids']:
        queue.transition(task_id, 'verified', 'Live evidence: ' + str(destination))
    return _compact_batch_result(
        queue, batch_id, now,
        evidence_path=str(destination),
        origin_main_sha=_origin_main_sha(repo),
    )


def process_identity(pid):
    """Executable path and start time (epoch seconds) of a process, from libproc. `ps` is setuid and cannot run under
    the external boundary; libproc answers in both cases."""
    import ctypes
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
    path = ctypes.create_string_buffer(4096)
    if libproc.proc_pidpath(pid, path, len(path)) <= 0:
        raise ValueError('process is not running: ' + str(pid))
    info = ctypes.create_string_buffer(136)  # struct proc_bsdinfo; pbi_start_tvsec is the uint64 at offset 120
    if libproc.proc_pidinfo(pid, 3, ctypes.c_uint64(0), info, len(info)) != len(info):
        raise ValueError('process start time unavailable: ' + str(pid))
    return path.value.decode(), int.from_bytes(info.raw[120:128], sys.byteorder)


def clone_bundle(source, destination):
    """Prefer APFS clones; publish only a complete newly created directory."""
    destination = Path(destination)
    if destination.exists() or destination.is_symlink():
        raise ValueError('artifact destination already exists: ' + str(destination))
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.verification-copy-', dir=destination.parent) as scratch:
        temporary = Path(scratch) / 'bundle'
        copied = subprocess.run(['cp', '-cR', str(source), str(temporary)], capture_output=True)
        if copied.returncode:
            # This path belongs exclusively to this invocation, including failed cp output.
            if temporary.is_symlink() or temporary.is_file():
                temporary.unlink()
            elif temporary.exists():
                shutil.rmtree(temporary)
            shutil.copytree(source, temporary, symlinks=True)
        temporary.rename(destination)


def fsync_directory(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def durable_attempt(path, value):
    with path.open('x') as output:
        json.dump(value, output)
        output.flush()
        os.fsync(output.fileno())
    fsync_directory(path.parent)


def write_attempt_atomic(path, value):
    """Create or replace an attempt record; a crash leaves the old or the new record, never a partial one."""
    with tempfile.NamedTemporaryFile('w', dir=path.parent, prefix=f'.{path.name}.', delete=False) as output:
        try:
            json.dump(value, output, indent=2)
            output.flush()
            os.fsync(output.fileno())
            os.replace(output.name, path)
        except BaseException:
            os.unlink(output.name)
            raise
    fsync_directory(path.parent)


def previous_attempts(marker):
    try:
        return int(json.loads(marker.read_text()).get('attempts', 1))
    except (OSError, ValueError, TypeError, AttributeError):
        return 1


from verification_queue import (CHECK_LANES, CancelRefused, HOST_DIRECTIVES_FRESH_SECONDS, INSTALL_LEASE_LIMIT_SECONDS, MAX_TRAIN_SKIPS,
                                MAX_TRAIN_WAIT_SECONDS, STALE_RESTART_WAIT, SlotDisplaced, TRAIN_MARKABLE, VerificationConflict, VerificationDeferred,
                                canonical, normalize_checks, run_lanes, shares_session)


class InstallRefused(ValueError):
    """Another batch holds the installed bundle. Nothing was staged, replaced or recorded."""

    def __init__(self, details):
        super().__init__(details['reason'])
        self.details = details


def minutes(seconds):
    return f'{int(seconds // 60)} min'


def lease_view(queue, now):
    """The install lease as `status` shows it, or None when no batch was installed through the queue."""
    lease = queue.install_lease(now)
    if lease is None:
        return None
    expired = now >= lease['expires_at']
    return dict(lease, holds=lease['active'] and not expired, expired=lease['active'] and expired,
                limit_seconds=lease['expires_at'] - lease['installed_at'],
                expires_in_seconds=max(0.0, lease['expires_at'] - now) if lease['active'] else 0.0)


def claim_install_lease(queue, batch_id, now, take_over=False):
    """Refuse an install of a different batch while the holder waits for live confirmation.

    Returns who was displaced (expired lease or explicit take-over), or None. Must run under the executor lock."""
    lease = lease_view(queue, now)
    if lease is None or lease['batch_id'] == batch_id or not lease['active']:
        return None
    displaced = dict(batch_id=lease['batch_id'], installed_at=lease['installed_at'],
                     age_seconds=lease['age_seconds'], task_ids=[t['id'] for t in lease['tasks']])
    if lease['expired']:
        return dict(displaced, reason='expired', at=now)
    if take_over:
        return dict(displaced, reason='take_over', at=now)
    tasks = ', '.join(f"{t['id']} ({t['title']})" for t in lease['tasks']) or 'no tasks'
    reason = (f"install refused: batch {lease['batch_id']} holds the installed bundle (tasks: {tasks}; installed "
              f"{minutes(lease['age_seconds'])} ago; waiting for {lease['waiting_for']}). Wait, or let its chat finish "
              f"with confirm-live (success) or fail-live (observed failure), or with the user's approval run install {batch_id} --take-over; "
              f"the lease expires {minutes(lease['limit_seconds'])} after install")
    raise InstallRefused(dict(state='refused', batch_id=batch_id, reason=reason, holder=lease,
                              options=['wait', 'holder runs confirm-live or fail-live',
                                       f'install {batch_id} --take-over (explicit, with the user)']))


def is_fresh_directives(directives, now):
    """Whether host directives still describe the running app; an old file says nothing about a restart."""
    if not isinstance(directives, dict):
        return False
    if '_app_alive' in directives and not directives['_app_alive']:
        return False
    if 'observerAliveAt' in directives:
        alive_at = directives['observerAliveAt']
        if not isinstance(alive_at, (int, float)) or not abs(float(now) - float(alive_at)) <= HOST_DIRECTIVES_FRESH_SECONDS:
            return False
    return True


def claim_pending_restart(queue, repo, batch_id, now, take_over=False, directives=None):
    """Refuse an install that would replace a build which another chat still waits to start.

    The live-confirmation lease does not cover this: a restart can wait after its holder was confirmed. Returns the
    holder that an explicit take-over displaces, or None. Must run under the executor lock."""
    lease = lease_view(queue, now)
    # Nobody waits any more for the build of a batch whose restart wait ran out.
    other = (lease is not None and lease['batch_id'] != batch_id
             and (queue.batch(lease['batch_id']) or {}).get('status') != STALE_RESTART_WAIT)
    pending = repo / f'build/.pending/{BUNDLE}'
    pending_exists = pending.exists() or pending.is_symlink()
    restart_pending = is_fresh_directives(directives, now) and directives.get('_restart_pending') is True
    if take_over:
        if other and (restart_pending or pending_exists):
            return dict(batch_id=lease['batch_id'], installed_at=lease['installed_at'], age_seconds=lease['age_seconds'],
                        task_ids=[t['id'] for t in lease['tasks']], reason='take_over', at=now)
        return None
    if not restart_pending and not (pending_exists and other):
        return None
    cause = 'an app restart is pending' if restart_pending else 'a staged build waits for the app restart'
    holder = f" (last installed batch: {lease['batch_id']})" if lease else ''
    reason = (f"install refused: {cause}{holder}. Wait until the app restarts, or with the user's approval run "
              f"install {batch_id} --take-over")
    raise InstallRefused(dict(state='refused', batch_id=batch_id, reason=reason, holder=lease,
                              options=['wait for the app restart', f'install {batch_id} --take-over (explicit, with the user)']))


def running_executables():
    """Real paths of all running executables via libproc (works under the external boundary where `ps` cannot run)."""
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
    count = libproc.proc_listallpids(None, 0)
    if count <= 0:
        raise OSError('process list unavailable')
    pids = (ctypes.c_int * (count + 256))()
    count = libproc.proc_listallpids(pids, ctypes.sizeof(pids))
    if count <= 0:
        raise OSError('process list unavailable')
    paths = set()
    for pid in pids[:count]:
        buffer = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(pid, buffer, len(buffer)) > 0:
            paths.add(os.path.realpath(buffer.value.decode()))
    return paths


def bundle_running_and_supports_staged_swap(destination):
    """True when `destination` is currently running and declares `SwitchboardStagedRestart` in its Info.plist."""
    executable = destination / f'Contents/MacOS/{EXECUTABLE}'
    plist = destination / 'Contents/Info.plist'
    if not executable.is_file() or not plist.is_file():
        return False
    try:
        if plistlib.loads(plist.read_bytes()).get('SwitchboardStagedRestart') is not True:
            return False
        return os.path.realpath(executable) in running_executables()
    except Exception:
        return False


def require_published_tip(repo, directory, batch_id):
    """A published batch may be installed only while no newer commit is on main, locally or on the remote."""
    from verification_snapshot import remote_tip
    record = json.loads((directory / 'publication-attempt.json').read_text())
    plan = record['plan']
    head = plan['head']
    newer = subprocess.run(['git', '-C', str(repo), 'rev-list', '--count', f'{head}..refs/heads/main'],
                           capture_output=True, text=True, env=_git_env())
    if newer.returncode:
        raise ValueError('cannot compare the published commit with main: ' + newer.stderr.strip())
    if plan['target_ref'] != 'refs/heads/main' or newer.stdout.strip() != '0' or remote_tip(repo, record['remote'], plan['target_ref']) != head:
        raise ValueError(f'batch {batch_id} is published, but its commit {head[:12]} is not the tip of main, so its bundle '
                         f'is older than main; {BUILD_FROM_MAIN_STEP}')


def bundle_contains(repo, bundle, head):
    """Whether a clean bundle was built from `head`, a later commit, or a snapshot with the same app code."""
    try:
        info = json.loads((bundle / 'Contents/Resources/build-info.json').read_text())
    except (OSError, ValueError):
        return False
    commit = info.get('commit')
    if info.get('dirty') is not False or not isinstance(commit, str) or not re.fullmatch(r'[0-9a-f]{7,40}', commit):
        return False
    git = ['git', '-C', str(repo)]
    if subprocess.run([*git, 'merge-base', '--is-ancestor', head, commit], capture_output=True, env=_git_env()).returncode == 0:
        return True
    changed = changed_app_code(repo, commit, head)
    return changed is not None and not changed


def changed_app_code(repo, old, new):
    """App code files that differ between two commits, or None when git cannot compare them."""
    result = subprocess.run(['git', '-C', str(repo), 'diff', '--name-only', '--no-renames', '-z', old, new, '--'],
                            capture_output=True, env=_git_env())
    if result.returncode:
        return None
    return [f for f in result.stdout.decode('utf-8', errors='surrogateescape').split('\x00') if f and is_app_code(f)]


def report_installed_app(repo, state_dir, batch_id, result, plan=None):
    """Add `installed_app` to a publication result with app code: whether the bundle that loads next contains it."""
    plan = plan or result['plan']
    if changed_app_code(repo, plan['expected_remote_base'], plan['head']) == []:
        return
    build = repo / 'build'
    pending = (build / f'.pending/{BUNDLE}').is_dir()
    if bundle_contains(repo, build / (f'.pending/{BUNDLE}' if pending else BUNDLE), plan['head']):
        result['installed_app'] = {'state': 'restart_pending' if pending else 'installed'}
        return
    directory = state_dir / 'batches' / batch_id
    installable = (directory / f'artifact/{BUNDLE_EXECUTABLE}').is_file()
    step = (f'run `python3 scripts/verify-project.py install {batch_id}`, then call request_app_restart once'
            if installable else BUILD_FROM_MAIN_STEP)
    note = f'Published, but the installed and running app do not contain this change. Next: {step}.'
    result['installed_app'] = {'state': 'stale', 'next': step, 'note': note}
    print(note, file=sys.stderr, flush=True)


def install_batch(queue, repo, state_dir, batch_id, take_over=False, now=time.time, requester=None, directives=None,
                  claim_expired=False, allow_pool_slot=False):
    """Publish bundle locally once; stage beside a live bundle that promotes on exit, else retain old bundle."""
    refuse_pool_slot('install', (repo, Path.cwd()), solo=allow_pool_slot)
    with queue.executor():
        ts = now()
        # First of all: a restart wait that ran out gives up its lease, which would otherwise refuse this install.
        queue.reconcile_directives(directives, now=ts)

        def claim_bundle():
            lease_holder = claim_install_lease(queue, batch_id, ts, take_over)
            # Always checked: an expired lease does not permit replacing a build that waits for the restart.
            pending_holder = claim_pending_restart(queue, repo, batch_id, ts, take_over, directives)
            return lease_holder or pending_holder

        displaced = None
        if not take_over:
            slot = queue.release_slot(ts)
            if slot and slot['batch_id'] != batch_id and queue.reclaim_reason(slot, ts, directives, claim_expired):
                # A reclaim blocks the holder's tasks, which would end its install lease before the lease is checked.
                displaced = claim_bundle()
            queue.check_slot_ownership(batch_id, requester=requester, now=ts, directives=directives,
                                       require_slot_for_live=False, claim_expired=claim_expired)
        batch = queue.batch(batch_id)
        if not batch:
            raise ValueError('unknown batch: ' + batch_id)
        if batch['status'] not in ('verified', 'awaiting_live', 'published'):
            raise ValueError(f"batch {batch_id} is {batch['status']}; installation requires completed machine checks (verified, awaiting_live or published)")
        displaced = displaced or claim_bundle()
        directory = state_dir / 'batches' / batch_id
        artifact = directory / f'artifact/{BUNDLE}'
        executable = artifact / f'Contents/MacOS/{EXECUTABLE}'
        if not executable.is_file():
            raise ValueError(f"batch {batch_id} is {batch['status']} and has no archived native build"
                             + (f'; {BUILD_FROM_MAIN_STEP}' if batch['status'] == 'published' else ''))
        if batch['status'] == 'published':
            require_published_tip(repo, directory, batch_id)
        archived = json.loads((directory / 'artifact/identity.json').read_text())
        from verification_snapshot import bundle_digest, verify_build_info, verify_snapshot
        manifest = verify_snapshot(repo, directory / 'snapshot/manifest.json')
        verify_build_info(artifact, manifest)
        if archived['tree'] != manifest['tree'] or digest(executable) != archived['executable_sha256'] or bundle_digest(artifact) != archived['bundle_sha256']:
            raise ValueError('archived executable changed after verification')
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(artifact)], check=True)
        build = repo / 'build'
        build.mkdir(exist_ok=True)
        with host_locks.acquire_app_install_lock(timeout_seconds=host_resources.load_config()['slotWaitTimeoutSeconds']):
            marker = directory / 'install-attempt.json'
            record = {'state': 'installing', 'executable_sha256': digest(executable), 'started_at': time.time()}
            if displaced:
                record['displaced'] = displaced
            reinstall = marker.exists()
            if reinstall:
                record['attempts'] = previous_attempts(marker) + 1
            write_attempt_atomic(marker, record)
            stage = Path(tempfile.mkdtemp(prefix='verification-install-', dir=build)) / BUNDLE
            clone_bundle(artifact, stage)
            subprocess.run(['codesign', '--verify', '--deep', '--strict', str(stage)], check=True)
            if bundle_digest(stage) != archived['bundle_sha256']:
                raise ValueError('staged bundle differs from verified archive')
            destination = build / BUNDLE
            pending_dir = build / '.pending'
            pending = pending_dir / BUNDLE
            backup = build / '.replaced' / (EXECUTABLE + '-' + str(time.time_ns()) + '.app')
            staged_for_restart = bundle_running_and_supports_staged_swap(destination)
            # Durable lease before the bundle is staged or replaced: a crash after this point still blocks other batches.
            previous_lease = queue.record_install_lease(batch_id, now(), displaced)
            if staged_for_restart:
                pending_dir.mkdir(exist_ok=True)
                stale_pending = pending_dir / ('.previous-' + str(time.time_ns()) + '.app')
                try:
                    if pending.exists() or pending.is_symlink():
                        pending.rename(stale_pending)
                    stage.rename(pending)
                except BaseException:
                    if stale_pending.exists() or stale_pending.is_symlink():
                        stale_pending.rename(pending)
                    queue.restore_install_lease(previous_lease)
                    raise
                if stale_pending.exists():
                    shutil.rmtree(stale_pending, ignore_errors=True)
                stage.parent.rmdir()
                record['state'] = 'staged'
                record['staged_at'] = time.time()
                record['pending'] = str(pending)
                record['destination'] = str(destination)
                write_attempt_atomic(marker, record)
            else:
                try:
                    if destination.exists():
                        backup.parent.mkdir(exist_ok=True)
                        destination.rename(backup)
                    stage.rename(destination)
                except BaseException:
                    if backup.exists():
                        backup.rename(destination)
                    # The previous bundle is back in place (or was never moved), so its lease is too.
                    queue.restore_install_lease(previous_lease)
                    raise
                if pending.exists():
                    shutil.rmtree(pending, ignore_errors=True)
                stage.parent.rmdir()
                record['state'] = 'installed'
                record['installed_at'] = time.time()
                record['destination'] = str(destination)
                write_attempt_atomic(marker, record)
        if displaced:
            note = (f"install: took over the install lease of batch {displaced['batch_id']} (installed "
                    f"{minutes(displaced['age_seconds'])} ago): "
                    + ('the stale lease had expired' if displaced['reason'] == 'expired' else 'explicit --take-over'))
            print(note, file=sys.stderr, flush=True)
        if batch['spec'].get('needs_live'):
            queue.advance_slot_stage(batch_id, 'awaiting_restart', now=now(), requester=requester)
        result = request_restart(repo, directory / 'restart-attempt.json', allow_overwrite=reinstall)
        if displaced:
            result['displaced'] = displaced
        after_restart = {'awaiting_live': 'confirm-live', 'verified': 'publish', 'published': 'project_diagnostics app'}[batch['status']]
        response = {'state': 'waiting_for_restart', 'batch_id': batch_id, 'artifact': str(destination), 'next': after_restart, **result}
        if staged_for_restart:
            response['staged_pending'] = str(pending)
        return response


RESTART_TOOL_STEP = ('Installed. The restart was not requested from here: under the external boundary the restart script '
                     'cannot reach the running app. Call the app-owned request_app_restart tool exactly once (no retry, '
                     'also after an error), then end the turn and wait for the continuation message.')


def request_restart(repo, restart, environ=None, allow_overwrite=False):
    """Persist intent before delivery; an uncertain delivery is never repeated, except by an
    explicit reinstall (`allow_overwrite`). Under the external boundary the agent
    asks the app through its own tool instead (channel 3), so nothing is started from here."""
    environ = os.environ if environ is None else environ
    record_attempt = write_attempt_atomic if allow_overwrite else durable_attempt
    if environ.get('SWITCHBOARD_EXTERNAL_SANDBOX') == '1':
        record_attempt(restart, {'state': 'tool_required', 'recorded_at': time.time()})
        print(RESTART_TOOL_STEP, file=sys.stderr, flush=True)
        return {'restart': 'call request_app_restart once', 'restart_note': RESTART_TOOL_STEP}
    record_attempt(restart, {'state': 'requested', 'requested_at': time.time()})
    subprocess.run(['zsh', 'scripts/request-app-restart.sh'], cwd=repo, check=True)
    return {'restart': 'requested'}


def _apply_local_sync_note(result, branch):
    """Say whether the local branch already has the published commit, from the recorded `local_sync`."""
    sync = result.get('local_sync') or {}
    if sync.get('state') in ('synced', 'fast_forwarded'):
        result['note'] = 'Local branch already fast-forwarded; do NOT run git reset --hard.'
    elif sync.get('state') == 'blocked':
        conflicting = sync.get('conflicting_files') or []
        already = sync.get('already_published_files') or []
        stale = sync.get('stale_changelog_fragments') or []
        behind = sync.get('behind_commits')
        details = []
        if isinstance(behind, int) and behind > 0:
            details.append(f'local {branch} is {behind} commit(s) behind')
        if conflicting:
            shown = ', '.join(conflicting[:5]) + ('…' if len(conflicting) > 5 else '')
            details.append(f'conflicting dirty file(s): {shown}')
        if already:
            details.append(f'{len(already)} dirty file(s) already match published commits')
        if stale:
            details.append(f'{len(stale)} stale changelog.d/ fragment(s)')
        detail_suffix = (' [' + '; '.join(details) + ']') if details else ''
        recovery = (
            f'Resolve the conflicting file(s), then run `python3 scripts/verify-project.py sync-local --branch {branch}` '
            f'(or `git fetch origin {branch}` and `git merge --ff-only origin/{branch}` on {branch}); '
            'do NOT run git reset --hard.'
            if (conflicting or already or stale)
            else f'Resolve that, then run `git fetch origin {branch}` and `git merge --ff-only origin/{branch}` on {branch}; '
                 'do NOT run git reset --hard.'
        )
        result['note'] = (f"Published, but local branch {branch} was NOT fast-forwarded: {sync.get('reason') or 'unknown reason'}"
                          f'{detail_suffix}. {recovery}')
        print(result['note'], file=sys.stderr, flush=True)
    else:
        result['note'] = (f'Published, but the local sync status of branch {branch} is unknown; check it with `git status` '
                          'and do NOT run git reset --hard.')


class HeadDrift(ValueError):
    """The branch moved after the combined check of a train. Nothing was pushed; the train is checked again."""

    def __init__(self, details):
        super().__init__(details['reason'])
        self.details = details


def require_train_head(queue, repo, train, expected_base):
    """A train is published only on the commit of its final combined check."""
    verified, head = train['verified_head_sha'], head_commit(repo)
    if verified is None:
        raise ValueError(f'train {train["id"]} has no verified HEAD; it needs a new combined check')
    expected = head_commit(repo, expected_base) if expected_base else verified
    if expected == head == verified:
        return
    if head == verified and expected != _origin_main_sha(repo):
        raise ValueError(f'expected remote base {expected[:12]} is not the verified HEAD {verified[:12]} of train {train["id"]}')
    reason = f'HEAD moved from {verified[:12]} after the combined check of train {train["id"]}; its tasks were queued for a new check'
    queue.recombine_train(train['id'], reason)
    raise HeadDrift({'state': 'recombining', 'train_id': train['id'], 'verified_head_sha': verified, 'head': head,
                     'expected_remote_base': expected, 'reason': reason, 'next': RECOMBINE_STEP.format(train['id'])})


RECOMBINE_STEP = ('run `git fetch origin` and `python3 scripts/verify-project.py sync-local`, then '
                  '`python3 scripts/verify-project.py train-run --train-id {}`')
PUSH_REJECTED = re.compile(r'\[(?:remote )?rejected\]|non-fast-forward|fetch first|stale info')


def settle_train_publication(queue, train, result):
    """Decide what an unconfirmed push of a train means. Other results and solo batches pass through.

    Only a push that Git refused is checked again on the new branch. After a lost answer the remote may already contain
    these commits below newer ones, so a repeat could publish them twice; that needs a person."""
    if train is None or result['state'] == 'published':
        return result
    if result['state'] == 'remote_changed' and PUSH_REJECTED.search(result.get('error') or ''):
        reason = 'The remote branch moved before the push; the train needs a new combined check'
        queue.recombine_train(train['id'], reason)
        return dict(result, state='publish_conflict', train_id=train['id'], train_state='recombining', reason=reason,
                    requeued_task_ids=train['survivor_task_ids'], next=RECOMBINE_STEP.format(train['id']))
    reason = 'The push was not confirmed and was not repeated: ' + (result.get('reconcile_error') or result.get('error') or result['state'])
    queue.end_train(train['id'], 'escalated', reason)
    return dict(result, state='escalated', attempt_state=result['state'], train_id=train['id'], reason=reason,
                next=f"inspect the remote branch, then run `python3 scripts/verify-project.py reconcile {train['batch_id']}`")


def publish_batch(queue, repo, state_dir, batch_id, messages_path=None, expected_base=None, branch='main', requester=None, directives=None, message=None,
                  claim_expired=False):
    from verification_snapshot import SnapshotError, publication_plan, publish_plan, reconcile_publication
    train = queue.train_for_batch(batch_id)
    if messages_path is not None and message is not None:
        raise ValueError('publish accepts either messages.json or --message, not both')
    with queue.executor():
        now = time.time()
        batch = queue.batch(batch_id)
        if batch and batch['status'] == 'cancelled':
            raise ValueError(f'batch {batch_id} is cancelled and cannot be published')
        queue.check_slot_ownership(batch_id, requester=requester, now=now, directives=directives, require_slot_for_live=False,
                                   claim_expired=claim_expired)
        if not batch or not all(queue.status(t)['status'] == 'verified' for t in batch['spec']['task_ids']):
            raise ValueError('publication requires every task verified')
        if batch['spec']['restrictions'].get('allow_publish') is False:
            raise ValueError('publication prohibited by restrictions')
        if train:
            require_train_head(queue, repo, train, expected_base)
        directory = state_dir / 'batches' / batch_id
        if batch['spec']['needs_live'] and not (directory / 'live-evidence.json').is_file():
            raise ValueError('publication requires recorded live evidence')
        if message is not None:
            clean_msg = message.strip()
            if not clean_msg:
                raise ValueError('--message must be non-empty')
            task_ids = batch['spec']['task_ids']
            if len(task_ids) != 1:
                raise ValueError('--message is only supported for single-task batches; pass a messages.json map')
            messages = {task_ids[0]: clean_msg}
        elif messages_path is not None:
            messages = json.loads(messages_path.read_text())
        else:
            messages = {task_id: queue.status(task_id)['commit_message'] for task_id in batch['spec']['task_ids']}
            missing = [task_id for task_id, text in messages.items() if not text]
            if missing:
                raise ValueError('no stored commit message for ' + ', '.join(missing) + '; pass a messages.json map, or --message for a single task')
        from verification_snapshot import prepare_checkout
        prepare_checkout(repo, directory / 'snapshot/manifest.json', checkout=state_dir / 'worktree')
        plan = publication_plan(repo, directory / 'snapshot/manifest.json', messages,
                                expected_base, branch=branch, checkout=state_dir / 'worktree')
        result = publish_plan(repo, plan, directory / 'publication-attempt.json')
        if train and result['state'] != 'published':
            try:
                result = reconcile_publication(repo, directory / 'publication-attempt.json')
            except (SnapshotError, OSError) as error:
                result = dict(result, reconcile_error=str(error))
            result = settle_train_publication(queue, train, result)
        if result['state'] == 'published':
            commits = {c['id']: c['commit'] for c in plan['commits']}
            for task_id in batch['spec']['task_ids']:
                queue.transition(task_id, 'published', 'Published exact verified snapshot', commit=commits.get(task_id))
            queue.complete_slot_for_batch(batch_id, now=time.time())
            _apply_local_sync_note(result, branch)
            report_installed_app(repo, state_dir, batch_id, result, plan)
        return result


def _host_npm_platform():
    """This host's (os, cpu) in npm's naming (Node's process.platform and process.arch)."""
    machine = platform.machine().lower()
    return sys.platform, {'x86_64': 'x64', 'amd64': 'x64', 'aarch64': 'arm64'}.get(machine, machine)


def _npm_platform_allows(entries, value):
    """npm's `os`/`cpu` rule: a matching `!value` excludes; otherwise a positive entry must match, if there is any."""
    entries = [entries] if isinstance(entries, str) else entries or []
    if '!' + value in entries:
        return False
    positive = [e for e in entries if not e.startswith('!')]
    return not positive or value in positive or 'any' in positive


def web_lockfile_matches_installed(batch_lock, installed_lock, host_os=None, host_cpu=None):
    """Whether node_modules/.package-lock.json is a complete install of package-lock.json on this host. Only optional
    packages for another os/cpu may be missing."""
    default_os, default_cpu = _host_npm_platform()
    host_os, host_cpu = host_os or default_os, host_cpu or default_cpu
    wanted, installed = ({k: v for k, v in (lock.get('packages') or {}).items() if k} for lock in (batch_lock, installed_lock))
    for key, package in installed.items():
        if key not in wanted or any(package.get(f) != wanted[key].get(f) for f in ('version', 'integrity', 'resolved')):
            return False
    return all(
        package.get('optional') is True
        and not (_npm_platform_allows(package.get('os'), host_os) and _npm_platform_allows(package.get('cpu'), host_cpu))
        for key, package in wanted.items() if key not in installed)


def _installed_web_lock(node_modules):
    """((sha256, mtime_ns), parsed content) of the install record that npm writes last."""
    path = node_modules / '.package-lock.json'
    data = path.read_bytes()
    return (hashlib.sha256(data).hexdigest(), path.stat().st_mtime_ns), json.loads(data)


def resolve_web_source(src_root, repo, batch_lock, host_os=None, host_cpu=None):
    """The first real Web/node_modules (submitting checkout, then repo) that is an install of `batch_lock`."""
    for root in dict.fromkeys((Path(src_root).resolve(), Path(repo).resolve())):
        candidate = root / 'Web/node_modules'
        if candidate.is_symlink() or not candidate.is_dir():
            continue
        try:
            installed = _installed_web_lock(candidate)[1]
        except (OSError, ValueError):
            continue
        if web_lockfile_matches_installed(batch_lock, installed, host_os, host_cpu):
            return candidate
    raise ValueError(f"Web/node_modules does not match the submitted Web/package-lock.json. Run 'cd {src_root}/Web && npm ci', then "
                     'resubmit. If the sandbox has no network access, request it through the normal approval or ask the user to run '
                     'the command; never drop or bypass the web checks')


def submitted_web_lock(src_root, base_sha, rel_files):
    """Web/package-lock.json as submitted: the working copy when it is in --files, else the base version."""
    relative = 'Web/package-lock.json'
    if relative in rel_files:
        path = src_root / relative
        if not path.is_file():
            raise ValueError(f'web checks require {relative}, but the submitted change deletes it')
        return json.loads(path.read_bytes())
    shown = subprocess.run(['git', '-C', str(src_root), 'show', f'{base_sha}:{relative}'], capture_output=True, env=_git_env())
    if shown.returncode:
        raise ValueError(f'web checks require {relative}, which is not in the base commit; add it to --files')
    return json.loads(shown.stdout)


def _remove_path(path, ignore_errors=False):
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path, ignore_errors=ignore_errors)


def _purge_web_caches(node_modules):
    for name in WEB_CACHES:
        _remove_path(node_modules / name)


def _staging_owner_alive(pid):
    try:
        os.kill(pid, 0)
    except PermissionError:
        return True
    except (ProcessLookupError, OverflowError):
        return False
    return True


def _clean_web_staging(staging):
    """Remove copies left by dead processes. The caller holds the executor lock, so its own PID's copies are stale too."""
    for entry in staging.iterdir():
        match = re.fullmatch(r'(?:web-nm|old)-([0-9]+)', entry.name)
        if match and (int(match[1]) == os.getpid() or not _staging_owner_alive(int(match[1]))):
            _remove_path(entry, ignore_errors=True)


def sync_web_node_modules(checkout, state_dir, src_root, repo, host_os=None, host_cpu=None):
    """Install a validated copy of the source Web/node_modules in the verification checkout, without network access.
    The caller holds the executor lock. The previous install stays in place until the copy is complete and valid."""
    checkout, state_dir = Path(checkout), Path(state_dir)
    batch_lock = json.loads((checkout / 'Web/package-lock.json').read_bytes())
    source = resolve_web_source(src_root, repo, batch_lock, host_os, host_cpu)
    before, _ = _installed_web_lock(source)
    target = checkout / 'Web/node_modules'
    stamp = state_dir / 'web-node-modules-stamp.json'
    expected = {'source': str(source), 'sha256': before[0], 'mtime_ns': before[1]}
    try:
        if not target.is_symlink() and json.loads(stamp.read_bytes()) == expected and _installed_web_lock(target)[0][0] == before[0]:
            return source
    except (OSError, ValueError):
        pass

    staging = state_dir / 'staging'
    staging.mkdir(parents=True, exist_ok=True)
    _clean_web_staging(staging)
    staged, old = staging / f'web-nm-{os.getpid()}', staging / f'old-{os.getpid()}'
    try:
        copied = subprocess.run(['cp', '-cR', str(source), str(staged)], capture_output=True)
        if copied.returncode:
            _remove_path(staged)
            copied = subprocess.run(['cp', '-R', str(source), str(staged)], capture_output=True)
            if copied.returncode:
                raise ValueError(f'cannot copy {source}: ' + copied.stderr.decode(errors='replace').strip()[-500:])
        _purge_web_caches(staged)
        try:
            staged_record, staged_lock = _installed_web_lock(staged)
            unchanged = staged_record[0] == before[0] and _installed_web_lock(source)[0] == before
        except (OSError, ValueError):
            unchanged = False
        if not unchanged or not web_lockfile_matches_installed(batch_lock, staged_lock, host_os, host_cpu):
            raise ValueError(f'{source} changed during the copy; wait until npm finishes, then resubmit')

        stamp.unlink(missing_ok=True)
        replaced = os.path.lexists(target)
        if replaced:
            os.rename(target, old)
        try:
            os.rename(staged, target)
        except BaseException:
            if replaced:
                os.rename(old, target)
            raise
    finally:
        _remove_path(staged, ignore_errors=True)
    _remove_path(old, ignore_errors=True)
    write_attempt_atomic(stamp, expected)
    return source


def prepare_web(batch, checkout, state_dir, repo):
    """Validate and sync web dependencies before any check runs, so a mismatch never costs a Swift build."""
    lock = checkout / 'Web/package-lock.json'
    if not lock.is_file():
        raise ValueError('web checks require Web/package-lock.json in the verified tree')
    batch_lock = json.loads(lock.read_bytes())
    roots = batch.get('web_source_roots') or [str(repo)]
    for index, root in enumerate(roots):
        try:
            resolve_web_source(root, repo, batch_lock)
        except ValueError:
            if index == len(roots) - 1:
                raise
            continue
        sync_web_node_modules(checkout, state_dir, root, repo)
        return


# Parallel probes share the Git worktree list, the web staging folder and its stamp.
_PREPARE_LOCK = threading.Lock()


def make_runner(repo, state_dir, queue=None, checkout=None, probe=False):
    """Runs checks of a batch in `checkout`. A `probe` only looks for a culprit: it keeps no artifact, and a test filter
    that names nothing in its tree passes, because the tests may belong to a task that the probe leaves out."""
    checkout = Path(checkout) if checkout else state_dir / 'worktree'
    prepared = {}
    last_check_ended = 0.0
    ended_lock = threading.Lock()  # The lanes of a batch end checks in different threads.
    def prepare(batch):
        from verification_snapshot import create_snapshot, prepare_checkout
        batch_id = batch['id']
        if batch_id not in prepared:
            tasks = batch['tasks']
            for task in tasks:
                if digest(task['patch']) != task['patch_digest']:
                    raise ValueError('submitted patch changed; submit a new task')
            destination = state_dir / 'batches' / batch_id
            from verification_snapshot import SnapshotError
            from verification_queue import VerificationConflict
            try:
                if (destination / 'snapshot/manifest.json').exists():
                    from verification_snapshot import verify_snapshot
                    manifest = verify_snapshot(repo, destination / 'snapshot/manifest.json')
                else:
                    manifest = create_snapshot(repo, batch['base'], tasks, destination / 'snapshot', allow_empty=probe)
                prepare_checkout(repo, destination / 'snapshot/manifest.json', checkout=checkout)
            except SnapshotError as error:
                raise VerificationConflict(str(error)) from error
            if any(c['kind'] in WEB_CHECKS for c in batch['checks']):
                prepare_web(batch, checkout, state_dir, repo)
            prepared[batch_id] = (manifest, fingerprint(checkout))
        return prepared[batch_id]

    def resolve_identity(batch):
        manifest, identity = prepare(batch)
        if any(t.get('toolchain', {}).get('tools') != identity['tools'] or t.get('toolchain', {}).get('environment') != identity['environment'] for t in batch['tasks']):
            raise ValueError('toolchain changed since submission; submit a new immutable task')
        resolved = hashlib.sha256(json.dumps({'tree': manifest['tree'], 'commit': manifest['commit'], 'fingerprint': identity}, sort_keys=True).encode()).hexdigest()
        if queue is not None:
            cached = queue.cached_result(resolved, batch['checks'], batch['toolchain'], batch['restrictions'])
            if cached:
                old = state_dir / 'batches' / cached['id'] / f'artifact/{BUNDLE}'
                new = state_dir / 'batches' / batch['id'] / f'artifact/{BUNDLE}'
                if old.is_dir():
                    clone_bundle(old, new)
                    shutil.copyfile(old.parent / 'identity.json', new.parent / 'identity.json')
        return resolved

    def runner(batch, check, log_path):
        nonlocal last_check_ended
        from verification_snapshot import verify_checkout
        batch_id = batch['id']
        with _PREPARE_LOCK:
            manifest, identity = prepare(batch)
        manifest_path = state_dir / 'batches' / batch_id / 'snapshot/manifest.json'
        verify_checkout(repo, manifest_path, checkout)
        if batch['restrictions'].get('allow_tests') is False and check['kind'].endswith('tests'):
            raise ValueError('tests prohibited by restrictions')
        if probe and check['kind'] == 'web-tests' and 'all' not in check['filters']:
            check = dict(check, filters=[f for f in check['filters'] if (checkout / 'Web' / f).is_file()])
            if not check['filters']:
                return 0
        reason = batch.get('scope_reason') or next((t.get('scope_reason') for t in batch['tasks'] if t.get('scope_reason')), None)
        argv, relative = command_for(check, reason)
        if check['kind'] != 'verification-tests':
            preflight(state_dir, since=last_check_ended, weight=slot_weight(check))
        if check['kind'] in WEB_CHECKS:
            _purge_web_caches(checkout / 'Web/node_modules')
        options = {}
        if check['kind'] == 'native-tests':
            options['env'] = {k: v for k, v in os.environ.items() if k != 'SWITCHBOARD_SKIP_PYTHON_CHECKS'}
            # A probe leaves tasks out, so its paths do not say which checks the failed batch ran.
            if not probe and not any(affects_python_checks(path) for task in manifest['tasks'] for path in task['paths']):
                options['env']['SWITCHBOARD_SKIP_PYTHON_CHECKS'] = '1'
        log = Path(log_path)
        log.parent.mkdir(parents=True, exist_ok=True)
        start = time.time()
        record = {'batch_id': batch_id, 'snapshot': manifest, 'fingerprint': identity, 'argv': argv, 'cwd': str(checkout / relative), 'started_at': start, 'artifact': str(checkout / f'build/{BUNDLE}'), 'publication': 'not_requested', 'live_verification': 'requires_explicit_publication_and_running_app_check',
                  'scope_reason': reason, 'allow_full_native_tests': bool(batch.get('allow_full_native_tests'))}
        metadata = log.with_suffix(log.suffix + '.json')
        metadata.write_text(json.dumps(record, indent=2, default=str))
        try:
            with log.open('w') as output:
                process = run_check(argv, cwd=checkout / relative, stdout=output, stderr=subprocess.STDOUT, lease_fd=batch.get('lease_fd'), **options)
            verify_checkout(repo, manifest_path, checkout)
            record['exit_code'] = process.returncode
            if process.returncode == host_locks.EXIT_BUSY and check['kind'] in ('build', 'native-tests'):
                # The wait for the locks ended without a start, so the check has no result. The queue reuses the empty log.
                from verification_queue import VerificationDeferred
                waited = (log.read_text(errors='replace').strip().splitlines() or ['no reason given'])[-1]
                log.write_text('')
                raise VerificationDeferred(f'host busy: {waited[:300]}; no check launched')
            output_text = log.read_text(errors='replace')
            if check['kind'] == 'native-tests' and re.search(r'Test run with\s+0\s+tests?\b', output_text, re.I) \
                    and not (probe and process.returncode == 0):
                record['zero_selected_tests'] = True
                record['exit_code'] = 2
                return 2
            if 'FLAKY (' in output_text:
                record['flaky'] = True
                record['exit_code'] = 2
                return 2
            if process.returncode == 0 and check['kind'] == 'build' and not probe:
                artifact = state_dir / 'batches' / batch_id / f'artifact/{BUNDLE}'
                clone_bundle(checkout / f'build/{BUNDLE}', artifact)
                record['artifact'] = str(artifact)
                record['artifact_sha256'] = digest(artifact / f'Contents/MacOS/{EXECUTABLE}')
                from verification_snapshot import bundle_digest, verify_build_info
                verify_build_info(artifact, manifest)
                (artifact.parent / 'identity.json').write_text(json.dumps({'tree': manifest['tree'], 'bundle_sha256': bundle_digest(artifact), 'executable_sha256': record['artifact_sha256']}))
            return process.returncode
        finally:
            record['finished_at'] = time.time()
            with ended_lock:
                last_check_ended = max(last_check_ended, record['finished_at'])
            record['elapsed_seconds'] = record['finished_at'] - start
            # Preserve the full native test log before the next check overwrites it.
            native_log = checkout / '.build/local-build/test-last.log'
            if check['kind'] == 'native-tests' and native_log.exists():
                shutil.copyfile(native_log, str(log) + '.native.log')
            metadata.write_text(json.dumps(record, indent=2, default=str))
    def admit(batch):
        heavy = [c for c in batch['checks'] if c['kind'] != 'verification-tests']
        if heavy:
            preflight(state_dir, since=last_check_ended, weight=max(map(slot_weight, heavy)))
    runner.admit = admit
    runner.resolve_identity = resolve_identity
    return runner


def head_commit(repo, ref='HEAD'):
    return subprocess.check_output(['git', '-C', str(repo), 'rev-parse', '--verify', ref + '^{commit}'], text=True, env=_git_env()).strip()


INFRA_TEXT = re.compile(r'ENOSPC|No space left on device|Killed: 9|\bMemoryError\b|syspolicyd crashed')
COMPILE_TEXT = re.compile(r'\.swift:\d+:\d+: error: |error: (?:emit-module|link) command failed|error: fatalError|\berror TS\d+')
FAILURE_LINE = re.compile(r'error:|\berror TS\d+|recorded an issue|\bFAIL(?:ED)?\b|\bfailed\b|✘|❌', re.I)
FAILURE_PATH = re.compile(r"(?<![A-Za-z0-9_-])((?:Sources|Tests|Web|src|scripts|[A-Za-z]+Runtime)/[A-Za-z0-9_./+-]+)|\(in target '([A-Za-z0-9_]+)'")
LOG_TAIL_CHARACTERS = 200_000
CheckResult = collections.namedtuple('CheckResult', 'verdict detail text', defaults=('', ''))


def classify_failure(kind, code=None, text='', error=None):
    """`infra` (the host failed, not the code), `timeout`, `compile` or `test`; None for an error that is neither.

    Only the end of the log can name the cause of the exit; a passing test may print the same words earlier."""
    if isinstance(error, (VerificationDeferred, MemoryError)):
        return 'infra'
    if error is not None:
        return 'infra' if INFRA_TEXT.search(f'{error}') else None
    if code == host_locks.EXIT_TIMEOUT:
        return 'timeout'
    if code in (host_locks.EXIT_BUSY, 137, -9) or INFRA_TEXT.search(text[-4000:]):
        return 'infra'
    return 'test' if kind.endswith('tests') and not COMPILE_TEXT.search(text) else 'compile'


def failing_targets(text):
    """Modules and folders that the failure lines of a log name. The tests of a module count for the module too."""
    targets = set()
    for line in text.splitlines():
        if FAILURE_LINE.search(line):
            for path, target in FAILURE_PATH.findall(line):
                name = target or ('Web' if path.startswith('src/') else touched_target(path))
                targets.update((name, name.removesuffix('Tests')))
    return targets


class TrainPaused(Exception):
    """The host stopped the checks; the train continues later."""


class IsolationBudget(Exception):
    """The search for a culprit used its probes or its time."""


class BaseBroken(Exception):
    """The base commit fails its checks without any task."""


class TrainEngine:
    """Checks one train up to a verified combined batch. The caller has made this process its leader.

    Every step is stored in `train_runs` before the next one starts. The search for culprits is a fixed sequence of
    questions, and `split_state['results']` answers those already asked, so a new leader simply asks from the start."""

    def __init__(self, queue, repo, state_dir, train_id, config, isolation_timeout=TRAIN_ISOLATION_TIMEOUT_SECONDS, clock=time.time):
        self.queue, self.repo, self.state_dir, self.id = queue, Path(repo).resolve(), Path(state_dir).resolve(), train_id
        self.config, self.isolation_timeout, self.clock = config, isolation_timeout, clock
        self.lease_fd = None

    def run(self):
        with self.queue.executor() as self.lease_fd:
            self.clean_probes()
            try:
                while True:
                    train = self.queue.train(self.id)
                    failing = train['split_state'].get('failing')
                    if self.isolate(train, failing) if failing else self.verify(train):
                        return self.queue.train(self.id)
            except TrainPaused as pause:
                detail, counted = pause.args
                return self.queue.pause_train(self.id, detail, counted=counted)
            except Exception as error:
                self.queue.end_train(self.id, 'escalated', f'{type(error).__name__}: {error}',
                                     leftover='conflict' if isinstance(error, VerificationConflict) else 'interrupted')
                raise

    # Combined check. `verify` and `isolate` return True when this train needs no further step now.

    def verify(self, train):
        head = head_commit(self.repo)
        if self.queue.is_base_broken(head):
            self.queue.end_train(self.id, 'base_broken', f'HEAD {head[:12]} fails its own checks; waiting for a new HEAD', leftover='base_broken')
            return True
        boarding = select_train_tasks(self.queue, self.repo, head, self.clock(), train_id=self.id, only=True)
        self.queue.settle_boarding(boarding.conflicts, boarding.skipped, [], head)
        task_ids = boarding.selected
        if not task_ids:
            self.queue.end_train(self.id, 'failed', 'No task of the train is left to check')
            return True
        toolchain = fingerprint(self.repo)
        runner = make_runner(self.repo, self.state_dir)
        checks = normalize_checks([c for t in task_ids for c in self.queue.status(t)['spec']['checks']])
        try:
            runner.admit({'checks': checks})
        except VerificationDeferred as error:
            # A busy host is an ordinary wait; only a broken one uses up the retries.
            raise TrainPaused(str(error), 'syspolicyd' in str(error)) from error
        spec = self.queue.start_train_batch(self.id, head, task_ids, toolchain)
        spec['lease_fd'] = self.lease_fd
        flaky = []
        def run(index, check, suffix=''):
            return self.check(runner, spec, check, f"{spec['id']}-{index:03d}-{check['kind']}{suffix}")
        def passed(result):
            return result.verdict == 'pass'
        pending = list(enumerate(spec['checks']))
        serial = len({CHECK_LANES[check['kind']] for _, check in pending}) == 1
        while pending:
            ended = run_lanes(pending, run, passed, serial)
            for *_, error in ended:
                if error is not None:
                    raise error
            pending = [item for item in pending if item[0] not in {index for index, _, result, _ in ended if passed(result)}]
            unsettled, was_serial = [e for e in ended if not passed(e[2])], serial
            # A failure of the code decides before a host problem of another lane.
            for index, check, result, _ in sorted(unsettled, key=lambda e: e[2].verdict in ('infra', 'timeout')):
                if result.verdict == 'infra' and not was_serial:
                    # The lanes may not fit on this Mac together; the check that found no room runs again alone.
                    serial = True
                    continue
                result = self.settle_timeout(result)
                if result.verdict == 'test' and len(task_ids) > 1:
                    self.queue.update_train(self.id, state='flake_check', detail=result.detail)
                    result = self.settle_timeout(run(index, check, '-retry'))
                    if passed(result):
                        flaky.append(check['kind'])
                        self.queue.update_train(self.id, state='running', detail=None)
                        pending = [item for item in pending if item[0] != index]
                        continue
                if result.verdict == 'infra':
                    raise TrainPaused(result.detail, True)
                targets = failing_targets(result.text)
                suspects = [t for t in task_ids if targets.intersection(self.queue.status(t)['touched_targets'])]
                split = dict(self.queue.train(self.id)['split_state'], failing={
                    'task_ids': task_ids, 'head': head, 'toolchain': toolchain, 'checks': spec['checks'], 'detail': result.detail,
                    'suspect': suspects[0] if len(suspects) == 1 else None})
                self.queue.fail_train_batch(self.id, spec['id'], split, result.detail)
                return False
        self.queue.pass_train_batch(self.id, spec['id'], head, 'Passed on a second run (flaky): ' + ', '.join(flaky) if flaky else None)
        return True

    def check(self, runner, spec, check, log_name):
        """Run one check once. This also runs in a probe thread, so it never touches the queue."""
        log = self.state_dir / 'logs' / (log_name + '.log')
        try:
            # A continued train may use the name of a killed attempt again.
            log.unlink(missing_ok=True)
            log.touch(exist_ok=False)
            code = runner(spec, check, log)
        except Exception as error:
            verdict = classify_failure(check['kind'], error=error)
            if verdict is None:
                raise
            return CheckResult(verdict, str(error))
        if code == 0:
            return CheckResult('pass')
        text = log.read_text(errors='replace')[-LOG_TAIL_CHARACTERS:]
        return CheckResult(classify_failure(check['kind'], code, text), f"{check['kind']} returned {code!r}", text)

    def settle_timeout(self, result):
        """The first timeout of a train may be a slow host; a second one is a failure of the code."""
        if result.verdict != 'timeout':
            return result
        split = self.queue.train(self.id)['split_state']
        if split.get('timed_out'):
            return result
        self.queue.update_train(self.id, split_state=dict(split, timed_out=True))
        return result._replace(verdict='infra', detail=result.detail + ' (timeout)')

    # Search for culprits.

    def isolate(self, train, failing):
        self.failing = failing
        task_ids = failing['task_ids']
        rows = [self.queue.status(t) for t in task_ids]
        if any(row['status'] not in ('queued', 'running') for row in rows):
            # A task was cancelled while the train was paused, so the known failure is of another set.
            self.queue.update_train(self.id, state='recombining', split_state=dict(train['split_state'], failing=None))
            return False
        self.tasks = {row['id']: row for row in rows}
        self.started, self.spent = self.clock(), train['split_state'].get('spent_seconds', 0.0)
        self.deadline = self.started + self.isolation_timeout - self.spent
        self.queue.enter_isolation(self.id, task_ids, self.deadline)
        self.culprits, self.conflicts = [], []
        try:
            if len(task_ids) == 1:
                self.culprits = list(task_ids)
            elif not self.evict_suspect(task_ids, failing['suspect']):
                self.split(task_ids)
        except IsolationBudget as error:
            # Tasks already proven guilty keep that result; only the undecided ones run alone.
            split = self.queue.train(self.id)['split_state']
            self.queue.settle_isolation(self.id, self.culprits, self.conflicts, split, failing['detail'])
            self.queue.end_train(self.id, 'failed', f'{error}; the remaining tasks run without a train', leftover='solo')
            return True
        except BaseBroken:
            detail = f"HEAD {failing['head'][:12]} fails its own checks"
            self.queue.record_base_health(failing['head'], 'base_broken', detail)
            self.queue.end_train(self.id, 'base_broken', detail, leftover='base_broken')
            return True
        split = dict(self.queue.train(self.id)['split_state'], failing=None)
        if self.queue.settle_isolation(self.id, self.culprits, self.conflicts, split, failing['detail']):
            return False
        self.queue.end_train(self.id, 'failed', 'No task of the train passed: ' + failing['detail'])
        return True

    def evict_suspect(self, group, suspect):
        """The log names the area of one task only: check the others without it, then the task alone."""
        if suspect is None or not self.passes([t for t in group if t != suspect]):
            return False
        (self.conflicts if self.passes([suspect]) else self.culprits).append(suspect)
        return True

    def split(self, group):
        """Halve a set that is known to fail until each failure is one task or one conflict between passing halves."""
        middle = (len(group) + 1) // 2
        halves = group[:middle], group[middle:]
        passed = self.probe(halves)
        if all(passed):
            self.conflicts.append(self.find_conflict(*halves))
        for half, ok in zip(halves, passed):
            if ok:
                continue
            if len(half) > 1:
                self.split(half)
                continue
            self.culprits.append(half[0])
            if len(self.culprits) == 2:
                self.require_healthy_base()

    def require_healthy_base(self):
        """Two tasks that fail alone may both be innocent, so the bare base decides before either is blamed."""
        try:
            healthy = self.passes([])
        except IsolationBudget:
            self.culprits.clear()
            raise
        if not healthy:
            raise BaseBroken()
        self.queue.record_base_health(self.failing['head'], 'healthy')

    def find_conflict(self, accepted, candidates):
        """The first candidate that breaks the accepted set. All candidates together do, so the last needs no probe."""
        for candidate in candidates[:-1]:
            if not self.passes(accepted + [candidate]):
                return candidate
            accepted = accepted + [candidate]
        return candidates[-1]

    def passes(self, group):
        return self.probe([group])[0]

    def probe(self, groups):
        """Whether each group of tasks passes on the base of the failed batch; two groups are checked at the same time."""
        key = lambda group: self.failing['head'] + ':' + canonical(group)
        results = self.queue.train(self.id)['split_state'].get('results', {})
        todo = [g for g in groups if key(g) not in results]
        limit = 2 * len(self.queue.train(self.id)['task_ids']) + 2
        if todo and self.queue.train(self.id)['attempts'] + len(todo) > limit:
            raise IsolationBudget(f'The search for a culprit used its {limit} probes')
        if todo and self.clock() >= self.deadline:
            raise IsolationBudget(f'The search for a culprit used its {self.isolation_timeout:.0f} s')
        paused = []
        def record(group, result):
            result = self.settle_timeout(result)
            if result.verdict == 'infra':
                paused.append((group, result.detail))
                return
            train = self.queue.train(self.id)
            split = train['split_state']
            split.setdefault('results', {})[key(group)] = result.verdict == 'pass'
            split['spent_seconds'] = self.spent + self.clock() - self.started
            self.queue.update_train(self.id, split_state=split, attempts=train['attempts'] + 1)
        if todo:
            with concurrent.futures.ThreadPoolExecutor(max_workers=2 if self.config['maxHeavyJobs'] >= 2 else 1) as pool:
                futures = {pool.submit(self.run_probe, self.probe_spec(g)): g for g in todo}
                for future in concurrent.futures.as_completed(futures):
                    record(futures[future], future.result())
        if paused and len(todo) > 1 and self.config['maxHeavyJobs'] >= 2:
            # Two app builds may not fit on this Mac at once; the one that found no room runs again alone.
            waiting, paused[:] = list(paused), []
            for group, _ in waiting:
                record(group, self.run_probe(self.probe_spec(group)))
        if paused:
            raise TrainPaused(paused[0][1], True)
        results = self.queue.train(self.id)['split_state']['results']
        return [results[key(g)] for g in groups]

    def probe_spec(self, group):
        """The batch of one probe. Its task IDs carry the probe ID, because its snapshot and ref are deleted afterwards and
        must not be the ones of a submitted task."""
        probe_id = 'bisect-' + uuid.uuid4().hex
        tasks = [self.tasks[t] for t in group]
        restrictions = next(iter(self.tasks.values()))['spec']['restrictions']
        shared = dict(base=self.failing['head'], restrictions=restrictions, needs_live=True, toolchain=self.failing['toolchain'])
        spec = self.queue.compose_batch(probe_id, shared,
                                        [self.queue.rebased(t, self.failing['toolchain'], probe_id + ':') for t in tasks],
                                        list(self.tasks.values()))
        return dict(spec, lease_fd=self.lease_fd, log_prefix=f"{self.queue.train(self.id)['batch_id']}-{probe_id}")

    def run_probe(self, spec):
        """Run in a pool thread: the queue's SQLite connection belongs to the main one."""
        checkout = self.state_dir / 'bisect-worktrees' / spec['id']
        runner = make_runner(self.repo, self.state_dir, checkout=checkout, probe=True)
        try:
            for index, check in enumerate(spec['checks']):
                result = self.check(runner, spec, check, f"{spec['log_prefix']}-{index:03d}-{check['kind']}")
                if result.verdict != 'pass':
                    return result
            return CheckResult('pass')
        except VerificationConflict as error:
            # The tasks apply together but not without the ones left out, so this set does not pass.
            return CheckResult('compile', str(error))
        finally:
            self.clean_probe(spec['id'])

    def clean_probe(self, probe_id):
        from verification_snapshot import cleanup_bisect_checkout
        directory = self.state_dir / 'batches' / probe_id
        try:
            snapshot_digest = json.loads((directory / 'snapshot/manifest.json').read_text())['digest']
        except (OSError, ValueError, KeyError):
            snapshot_digest = None
        with _PREPARE_LOCK:
            cleanup_bisect_checkout(self.repo, self.state_dir / 'bisect-worktrees' / probe_id, directory, snapshot_digest)

    def clean_probes(self):
        """Remove what a killed leader left. The executor lock is held, so nobody uses these folders."""
        left = {p.name for folder in ('bisect-worktrees', 'batches') for p in (self.state_dir / folder).glob('bisect-*')}
        for probe_id in sorted(left):
            self.clean_probe(probe_id)


Boarding = collections.namedtuple('Boarding', 'selected conflicts skipped stale')


def select_train_tasks(queue, repo, head, now, limit=None, train_id=None, only=False, applies=None):
    """Who may board on `head`, oldest first; nothing is changed. `applies` remembers the patches already checked on a head."""
    from verification_snapshot import check_patch_applies_to_head, check_patches_compatible
    applies = {} if applies is None else applies
    fitting, conflicts, stale = [], [], []
    for task in queue.train_candidates(train_id, only=only):
        if not only and task['train_id'] != train_id and (task['skip_count'] >= MAX_TRAIN_SKIPS or queue.eligible_wait(task, now) > MAX_TRAIN_WAIT_SECONDS):
            stale.append(task['id'])
            continue
        key = head, task['spec']['patch']
        if key not in applies:
            applies[key] = check_patch_applies_to_head(repo, head, task['spec']['patch'])
        if not applies[key]:
            conflicts.append(task['id'])
        elif not fitting or task['spec']['restrictions'] == fitting[0]['spec']['restrictions']:
            fitting.append(task)
    if not fitting:
        return Boarding([], conflicts, [], stale)
    compatible, skipped = check_patches_compatible(repo, head, [t['spec']['patch'] for t in fitting])
    selected = compatible[:limit]
    # Behind the last passenger a conflict may be with a task that did not board either.
    if len(selected) < len(compatible):
        skipped = [i for i in skipped if i < selected[-1]]
    return Boarding([fitting[i]['id'] for i in selected], conflicts, [fitting[i]['id'] for i in skipped], stale)


def handle_train_run(queue, repo, state_dir, requester, directives, train_id=None, no_debounce=False, reclaim_reason=None,
                     emit_output=True, clock=time.time, sleep=time.sleep):
    """Continue the unfinished train or start one from the queued tasks. Returns (exit code, payload); 2 means not now."""
    from verification_queue import ExecutorBusy
    def finish(code, payload):
        if emit_output:
            emit(payload)
        return code, payload
    queue.reconcile_directives(directives, now=clock())
    config = host_resources.load_config()
    observer_active = bool(directives and directives.get('_observer_active'))
    if directives and directives.get('_restart_pending'):
        return finish(2, {'state': 'deferred_restart_pending', 'reason': 'app restart is pending'})
    head, applies = head_commit(repo), {}
    queue.requeue_base_broken(head)

    def select(current=None):
        return select_train_tasks(queue, repo, head, clock(), config['maxBatchSize'], train_id=current, applies=applies)

    train = queue.train(train_id) if train_id else queue.resumable_train()
    if train_id and train is None:
        raise ValueError('unknown train: ' + train_id)
    boarding = None
    if train:
        answer = queue.resume_train(train['id'], requester, os.getpid(), reason=reclaim_reason, now=clock(), directives=directives,
                                    allow_enqueue=observer_active)
    else:
        boarding = select()
        if not boarding.selected:
            queue.settle_boarding(*boarding[1:], head, now=clock())
            return finish(0, {'state': 'nothing_to_run', **boarding._asdict()})
        busy = directives.get('busyChatRequesters') if is_fresh_directives(directives, clock()) else None
        # On a broken base the engine ends the train at once, so waiting for more passengers is useless.
        collects = (not no_debounce and not queue.is_base_broken(head) and config['trainDebounceSeconds'] > 0
                    and len(boarding.selected) < config['maxBatchSize'] and isinstance(busy, list) and len(busy) > 1)
        answer = queue.open_train(requester, os.getpid(), head, boarding.selected, now=clock(), directives=directives,
                                  deadline_at=clock() + config['trainDebounceSeconds'] if collects else None, allow_enqueue=observer_active)
    if answer['state'] != 'acquired':
        state = {'queued': 'queued_for_slot', 'busy': 'deferred_no_observer'}.get(answer['state'], answer['state'])
        if state == 'queued_for_slot':
            print('Release slot is held by another chat. End this turn without timers and wait for Switchboard to wake you.', file=sys.stderr, flush=True)
        return finish(2, dict(answer, state=state))
    train = answer['train']
    if train['state'] == 'collecting':
        while True:
            head = head_commit(repo)
            boarding = select(train['id'])
            if boarding.selected and boarding.selected != train['task_ids']:
                train = queue.seat_tasks(train['id'], boarding.selected, now=clock())
            remaining = train['deadline_at'] - clock()
            if remaining <= 0 or len(boarding.selected) >= config['maxBatchSize']:
                break
            sleep(min(remaining, TRAIN_POLL_SECONDS))
        train = queue.update_train(train['id'], state='pre_check', deadline_at=None)
    if boarding:
        queue.settle_boarding(*boarding[1:], head, now=clock())
    try:
        train = TrainEngine(queue, repo, state_dir, train['id'], config, clock=clock).run()
    except ExecutorBusy as error:
        train = queue.pause_train(train['id'], str(error), counted=False)
    try:
        queue.prune_batches(now=time.time())
    except Exception:
        pass
    payload = {'state': train['state'], 'batch_id': train['batch_id'], 'train': queue._public_train(train), 'batch': queue.batch(train['batch_id']) if train['batch_id'] else None}
    if train['state'] == 'awaiting_install':
        payload['next'] = f"python3 scripts/verify-project.py install {train['batch_id']}"
    return finish(2 if train['state'] == 'infra_requeue' else 0, payload)


if __name__ == '__main__':
    try:
        main()
    except (InstallRefused, CancelRefused, HeadDrift) as refusal:
        emit(refusal.details)
        print(f'verify-project: {refusal}', file=sys.stderr)
        sys.exit(1)
    except SlotDisplaced as displaced:
        emit(displaced.details)
        print(f'verify-project: {displaced}', file=sys.stderr)
        sys.exit(3)
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f'verify-project: {error}', file=sys.stderr)
        sys.exit(1)
