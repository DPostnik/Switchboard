#!/usr/bin/env python3
"""Unit tests for test selection in scripts/swift-task.py."""
import contextlib
import fcntl
import importlib.util
import io
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('swift_task', ROOT / 'scripts/swift-task.py')
swift_task = importlib.util.module_from_spec(spec)
spec.loader.exec_module(swift_task)


def test_targets_for_filters():
    both = ('AppCoreTests', 'AppUITests')
    assert swift_task.targets_for_filters([]) == both
    assert swift_task.targets_for_filters(['QueueTests']) == ('AppUITests',)
    assert swift_task.targets_for_filters(['AgentCommandPolicyTests']) == ('AppCoreTests',)
    assert swift_task.targets_for_filters(['QueueTests', 'AgentCommandPolicyTests']) == both
    assert swift_task.targets_for_filters(['AppCoreTests.someTest']) == ('AppCoreTests',)
    assert swift_task.targets_for_filters(['AppUITests.someTest']) == ('AppUITests',)
    assert swift_task.targets_for_filters([r'(?:^|[/.])(?:AgentCommandPolicyTests|ExternalSandboxTests)\.swift:']) == ('AppCoreTests',)
    assert swift_task.targets_for_filters([r'(?:^|[/.])(?:QueueTests|MobileInteractionTests)\.swift:']) == ('AppUITests',)
    assert swift_task.targets_for_filters([r'(?:^|[/.])(?:QueueTests|AgentCommandPolicyTests)\.swift:']) == both
    # Bare function names, @Suite names, and unknown regexes must safely fall back to all targets.
    assert swift_task.targets_for_filters(['chatControlsDoNotPushTextOutsideNarrowDetail']) == both
    assert swift_task.targets_for_filters(['UnknownFileTests']) == both
    assert swift_task.targets_for_filters([r'[./](?:someFailedTest)\(']) == both

    assert swift_task.targets_for_filters([r'^AppCoreTests\.a\(', r'^AppCoreTests\.Suite/']) == ('AppCoreTests',)
    assert swift_task.targets_for_filters([r'^AppCoreTests\.a\(', r'^AppUITests\.b\(']) == both


CORE_FIXTURE = """
// @Test(.tags(.critical)) func commentedOut() {}
@Test func plain() { let text = "@Test(.tags(.critical)) func inString() {}" }
@Test(.tags(.critical)) func topLevel() {}
@Test(
    "Name with ) and .tags(.quarantine)", // note )
    .enabled(if: check(1)),
    .tags(.quarantine, .critical),
    arguments: [("a", 1), ("(", 2)]
) @MainActor
func multiLine(_ value: (String, Int)) async throws {}
@Test(.tags(.criticalPath)) func otherTag() {}
"""
DESK_FIXTURE = """
@MainActor @Suite(.serialized, .tags(.critical)) final class WholeSuite {
    @Test func member() {}
}
@Suite struct Mixed {
    @Test(.tags(.critical)) @MainActor func inside() {}
    @Test func outside() {}
}
extension Mixed {
    struct Nested {
        @Test(.tags(Tag.critical), arguments: [1]) func deep(value: Int) {}
    }
}
@MainActor @Test(.tags(.critical)) func afterSuite() {}
"""


def test_tagged_test_patterns():
    with tempfile.TemporaryDirectory() as root:
        for target, source in [('AppCoreTests', CORE_FIXTURE), ('AppUITests', DESK_FIXTURE)]:
            (Path(root) / target).mkdir()
            (Path(root) / target / 'Fixture.swift').write_text(source)
        critical = swift_task.tagged_test_patterns('critical', root)
        assert critical == [
            r'^AppCoreTests\.topLevel\(', r'^AppCoreTests\.multiLine\(', r'^AppUITests\.WholeSuite/',
            r'^AppUITests\.Mixed/(?:\w+/)*inside\(', r'^AppUITests\.Mixed/(?:\w+/)*deep\(', r'^AppUITests\.afterSuite\(',
        ], critical
        assert swift_task.tagged_test_patterns('quarantine', root) == [r'^AppCoreTests\.multiLine\(']
        matches = lambda test_id: any(re.search(pattern, test_id) for pattern in critical)
        assert matches('AppUITests.Mixed/Nested/deep(value:)/Fixture.swift:12:9')
        assert not matches('AppUITests.Mixed/outside()/Fixture.swift:7:5')
        assert not matches('AppCoreTests.topLevelOther()/Fixture.swift:4:1')
        # A tagged test that cannot be resolved must fail loudly, never drop out of the selection.
        (Path(root) / 'AppCoreTests/Fixture.swift').write_text('@Test(.tags(.critical)) func `raw name`() {}\n')
        try:
            swift_task.tagged_test_patterns('critical', root)
        except RuntimeError:
            pass
        else:
            raise AssertionError('an unreadable tagged test was ignored')


def test_run_tests_passes_skips_to_the_run_and_its_retry():
    commands = []

    def execute(command):
        commands.append(command)
        if len(commands) == 1:
            error = subprocess.CalledProcessError(1, command)
            error.failed_tests = {'flaky'}
            raise error

    with contextlib.redirect_stdout(io.StringIO()):
        swift_task.run_tests(execute, ['run'], ['A'], skips=['Q'])
    assert commands[0] == ['run', '--filter', 'A', '--skip', 'Q']
    assert commands[1][-2:] == ['--skip', 'Q'] and '--no-parallel' in commands[1]


def test_build_only_targets():
    both = ('AppCoreTests', 'AppUITests')
    select = swift_task.build_only_targets
    assert select([], [], []) == both
    assert select(['AppUITests', 'AppUITests'], ['AgentCommandPolicyTests'], ['Sources/AppMain/main.swift']) == ('AppUITests',)
    assert select(['AppUITests', 'AppCoreTests'], [], []) == both
    assert select([], ['QueueTests'], []) == ('AppUITests',)
    assert select([], ['AgentCommandPolicyTests'], ['Sources/AppCore/A.swift']) == ('AppCoreTests',)
    # The selected core tests do not compile these files.
    assert select([], ['AgentCommandPolicyTests'], ['Sources/AppUI/A.swift']) == both
    assert select([], ['QueueTests'], ['Sources/AppMain/main.swift']) == both


class FakeHold:
    """The locks of a task without any lock."""
    build_jobs, build_timeout, own_token = 3, 60, None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        pass

    def environment(self):
        return {'SWITCHBOARD_BUILD_TOKEN': 'token'}


def run_main(*arguments, selection=(None, 'x'), changed=()):
    """Run main() with a fake toolchain; return the commands that would build or test, and the printed text."""
    commands, printed, held = [], io.StringIO(), []
    sys.path.insert(0, str(ROOT / 'scripts'))
    import affected_tests
    with tempfile.TemporaryDirectory() as root, contextlib.redirect_stdout(printed), \
            mock.patch.object(sys, 'argv', ['swift-task.py', *arguments]), \
            mock.patch.object(swift_task, 'OUT', Path(root)), mock.patch.object(swift_task, 'LOG', Path(root) / 'log'), \
            mock.patch.object(swift_task, 'take_build_lock', side_effect=lambda app_build: held.append(app_build) or FakeHold()), \
            mock.patch.object(swift_task.Child, 'handle_signals'), \
            mock.patch.object(swift_task, 'capture', side_effect=lambda args: f'{root}/{args[-1]}'), \
            mock.patch.object(swift_task.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, '', '')), \
            mock.patch.object(swift_task, 'run_logged', side_effect=lambda command, *_: commands.append([str(x) for x in command])), \
            mock.patch.object(affected_tests, 'select', return_value=selection), \
            mock.patch.object(affected_tests, 'changed_files', return_value=list(changed)), \
            mock.patch.dict(os.environ, {'SWITCHBOARD_EXTERNAL_SANDBOX': '1', 'SWITCHBOARD_DATA_ROOT': root}):
        os.environ.pop('SWITCHBOARD_INDEX_STORE', None)
        swift_task.main()
        assert held == ['--app-build' in arguments]
    return commands, printed.getvalue()


def test_build_only_compiles_and_runs_nothing():
    cases = [
        (['--target', 'AppUITests'], {}, ['--target', 'AppUITests']),
        (['--target', 'AppUITests', '--target', 'AppCoreTests'], {}, ['--build-tests']),
        ([], {}, ['--build-tests']),
        (['--filter', 'AgentCommandPolicyTests'], {}, ['--target', 'AppCoreTests']),
        (['--changed', '--paths', 'x'], {'selection': (['QueueTests'], '1/2')}, ['--target', 'AppUITests']),
        (['--changed', '--paths', 'x'], {'selection': (['AgentCommandPolicyTests'], '1/2'), 'changed': ['Sources/AppUI/A.swift']}, ['--build-tests']),
        # A change without affected tests still has to compile.
        (['--changed'], {'selection': ([], '0/2')}, ['--build-tests']),
    ]
    for arguments, fakes, expected in cases:
        commands, printed = run_main('test', '--build-only', *arguments, **fakes)
        assert len(commands) == 1 and commands[0][1] == 'build', (arguments, commands)
        assert all(flag in commands[0] for flag in ['--sdk', '--force-resolved-versions', '--disable-index-store', '--disable-sandbox'])
        start = commands[0].index(expected[0])
        assert commands[0][start:start + len(expected)] == expected, (arguments, commands[0])
        assert commands[0][commands[0].index('-j') + 1] == '3'
        assert ('--build-tests' in commands[0]) != ('--target' in commands[0])
        assert 'no tests ran' in printed
    commands, printed = run_main('test', '--changed', selection=([], '0/2'))
    assert commands == [] and 'NO TESTS RUN' in printed
    commands, _ = run_main('test', '--target', 'AppUITests')
    assert commands[-1][1] == 'test' and commands[-1][commands[-1].index('--filter') + 1] == r'^AppUITests\.'


def test_invalid_option_combinations_are_refused():
    for arguments in (['build', '--build-only'], ['test', '--app-build'], ['build', '--target', 'AppUITests'], ['test', '--build-only', '--target', 'Other'],
                      ['test', '--critical', '--target', 'AppUITests'], ['test', '--target', 'AppUITests', '--filter', 'A']):
        with contextlib.redirect_stderr(io.StringIO()):
            try:
                run_main(*arguments)
            except SystemExit as error:
                assert error.code == 2, arguments
            else:
                raise AssertionError(f'{arguments} was accepted')


STOPPED_TASK = """
import importlib.util, io, signal, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location('swift_task', sys.argv[1])
task = importlib.util.module_from_spec(spec); spec.loader.exec_module(task)
task.host_locks.STOP_GRACE = 0.3
task.host_resources.free_disk_gb = lambda path=None: 500
task.CACHES = Path(sys.argv[2])
task.Child.handle_signals()
command = [sys.executable, '-c', sys.argv[4], sys.argv[2]]
with task.take_build_lock() as hold, task.Child.limits(hold):
    if sys.argv[3] == 'timeout': signal.setitimer(signal.ITIMER_REAL, 1.5)
    task.run_logged(command, False, io.StringIO()) if sys.argv[3] == 'run_logged' else task.run(command)
"""
# A compiler that ignores SIGTERM, with a child that does the same.
STUBBORN_BUILD = """
import os, signal, sys, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
child = os.fork()
if child:
    with open(sys.argv[1] + '/new', 'w') as handle: handle.write(f'{os.getpid()} {child}')
    os.rename(sys.argv[1] + '/new', sys.argv[1] + '/pids')
time.sleep(60)
"""


def test_the_app_build_takes_more_slots_and_excludes_other_app_builds():
    with tempfile.TemporaryDirectory() as root, mock.patch.object(swift_task, 'CACHES', Path(root)):
        config = swift_task.host_resources.load_config(root)
        everyday, app = swift_task.take_build_lock(), swift_task.take_build_lock(True)
        assert (everyday.weight, everyday.app_build) == (1, False)
        assert (app.weight, app.app_build) == (config['fullAppBuildSlotWeight'], True)
        assert everyday.checkout == app.checkout == str(ROOT)
        # The caller may ask for fewer compiler jobs, never for more than its share.
        for value, expected in [('1', 1), ('9999', swift_task.host_resources.effective_build_jobs(config, 1, everyday.hardware, 9999))]:
            with mock.patch.dict(os.environ, {'SWITCHBOARD_BUILD_JOBS': value}):
                assert everyday.build_jobs == expected


def test_a_busy_host_ends_the_task_with_75():
    with tempfile.TemporaryDirectory() as home:
        caches = Path(home) / 'Library/Caches/Switchboard'
        caches.mkdir(parents=True)
        (caches / 'host-resources.json').write_text('{"minFreeDiskGB": 100}')
        code = ('import runpy, sys\nsys.path.insert(0, sys.argv[1] + "/scripts")\nimport os\n'
                'os.statvfs = lambda path: type("Info", (), {"f_bavail": 1, "f_frsize": 4096})()\n'
                'script = sys.argv[1] + "/scripts/swift-task.py"\nsys.argv = [script, "build"]\nrunpy.run_path(script, run_name="__main__")')
        environment = {key: value for key, value in os.environ.items() if key not in ('SWITCHBOARD_HELD_LOCKS', 'SWITCHBOARD_LEGACY_BUILD_LOCK')}
        result = subprocess.run([sys.executable, '-B', '-c', code, str(ROOT)], capture_output=True, text=True,
                                env=dict(environment, HOME=home, SWITCHBOARD_IGNORE_HOST_HEALTH='1'))
        assert result.returncode == 75 and 'low_disk_space' in result.stderr, result


def test_a_stop_ends_the_build_and_frees_the_lock():
    for runner, number in [('run', signal.SIGTERM), ('run_logged', signal.SIGTERM), ('run_logged', signal.SIGINT), ('timeout', None)]:
        with tempfile.TemporaryDirectory() as root:
            task = subprocess.Popen([sys.executable, '-c', STOPPED_TASK, str(ROOT / 'scripts/swift-task.py'), root, runner, STUBBORN_BUILD])
            pids = []
            try:
                deadline = time.monotonic() + 20
                while not (Path(root) / 'pids').exists():
                    assert task.poll() is None and time.monotonic() < deadline, 'the build did not start'
                    time.sleep(0.02)
                pids = [int(pid) for pid in (Path(root) / 'pids').read_text().split()]
                if number:
                    task.send_signal(number)
                assert task.wait(timeout=15) == (128 + number if number else 124)
                deadline = time.monotonic() + 5
                while any(alive(pid) for pid in pids):
                    assert time.monotonic() < deadline, 'a build process outlived the stop'
                    time.sleep(0.02)
                for name in ('build.lock', 'locks/heavy-slot-0.lock'):
                    with (Path(root) / name).open('r+') as handle:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            finally:
                task.kill()
                task.wait()
                for pid in pids:
                    if alive(pid):
                        os.kill(pid, signal.SIGKILL)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


def test_a_stop_during_the_start_still_ends_the_child():
    child = swift_task.Child
    real = subprocess.Popen
    started = []

    def popen(*args, **kwargs):
        started.append(real(*args, **kwargs))
        child.on_signal(signal.SIGTERM, None)  # The caller does not know the process yet.
        return started[0]

    try:
        with mock.patch.object(swift_task.subprocess, 'Popen', side_effect=popen):
            child.start(['/bin/sleep', '60'])
    except SystemExit as error:
        assert error.code == 128 + signal.SIGTERM
        assert started[0].wait(timeout=5) == -signal.SIGTERM
    else:
        raise AssertionError('the stop was lost')
    finally:
        started[0].kill()
        child.process = child.stop_signal = None


def test_host_health_hold_and_fixture_launcher_recording():
    with tempfile.TemporaryDirectory() as root:
        reports = Path(root) / 'reports'
        reports.mkdir()
        fixture_file = Path(root) / 'cache/last-fixture.txt'
        now = 1_800_000_000.0

        def touch(name, age):
            path = reports / name
            path.write_text('{}')
            mtime = now - age
            os.utime(path, (mtime, mtime))

        # Verify fixture-launcher records its launched path into SWITCHBOARD_LAST_FIXTURE_FILE.
        launcher = ROOT / 'Tests/Fixtures/fixture-launcher'
        fixture_bin = Path(root) / 'my-suite/fake-codex'
        fixture_bin.parent.mkdir(parents=True)
        (fixture_bin.parent / 'fake-codex.fixture').write_text('#!/bin/sh\necho ok\n')
        fixture_bin.symlink_to(launcher)
        env = dict(os.environ, SWITCHBOARD_LAST_FIXTURE_FILE=str(fixture_file))
        out = subprocess.check_output([str(fixture_bin)], env=env, text=True).strip()
        assert out == 'ok'
        assert fixture_file.read_text().strip() == str(fixture_bin)
        assert [path.name for path in fixture_file.parent.iterdir()] == ['last-fixture.txt']

        # Below threshold (2 recent + 1 old + 1 unrelated) -> allowed.
        touch('syspolicyd-2026-12-28-150500.ips', 200)
        touch('syspolicyd-2026-12-28-151000.ips', 100)
        touch('syspolicyd-2026-12-28-130000.ips', 3700)
        touch('Google Chrome-2026-12-28-151100.ips', 10)
        swift_task.check_host_health(reports_dir=reports, fixture_file=fixture_file, now=now)

        # 3rd recent crash -> blocked, naming the last launched fixture.
        touch('syspolicyd-2026-12-28-151500.ips', 5)
        try:
            swift_task.check_host_health(reports_dir=reports, fixture_file=fixture_file, now=now)
        except SystemExit as error:
            message = str(error)
            assert 'syspolicyd crashed 3 times' in message, message
            assert 'my-suite/fake-codex' in message, message
        else:
            raise AssertionError('expected host health hold at 3 crashes')

        # Explicit override allows bypass when set.
        with mock.patch.dict(os.environ, {'SWITCHBOARD_IGNORE_HOST_HEALTH': '1'}):
            swift_task.check_host_health(reports_dir=reports, fixture_file=fixture_file, now=now)


if __name__ == '__main__':
    test_targets_for_filters()
    test_tagged_test_patterns()
    test_run_tests_passes_skips_to_the_run_and_its_retry()
    test_build_only_targets()
    test_build_only_compiles_and_runs_nothing()
    test_invalid_option_combinations_are_refused()
    test_the_app_build_takes_more_slots_and_excludes_other_app_builds()
    test_a_busy_host_ends_the_task_with_75()
    test_a_stop_ends_the_build_and_frees_the_lock()
    test_a_stop_during_the_start_still_ends_the_child()
    test_host_health_hold_and_fixture_launcher_recording()
    print('swift-task selection tests passed.')
