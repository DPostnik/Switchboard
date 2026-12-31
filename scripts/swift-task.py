#!/usr/bin/env python3
"""Prefer SwiftPM; support the locally broken CLT installation without changing it."""
import argparse
import datetime
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True  # The build copies ChatDirectoryRuntime into the app.
ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('host_locks', ROOT / 'ChatDirectoryRuntime/host_locks.py')
host_locks = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(host_locks)
host_resources, Child = host_locks.host_resources, host_locks.Child
OUT = ROOT / '.build/local-build'
LOG = OUT / 'test-last.log'
# Lines worth showing in compact test output; everything goes to LOG.
SHOWN = re.compile(r'error:|fatal error|✘|Test run with|Expectation failed|recorded an issue|Fatal|Crash|signal [0-9]|exited with')
SHOWN_LIMIT = 60
FAILED_TEST = re.compile(r'✘ Test (\w+)\(.*\) (?:with \d+ test cases? )?failed after')
RAN_TESTS = re.compile(r'Test run with [1-9]\d* tests?')
TEST_TARGETS = ('AppCoreTests', 'AppUITests')
# Executable products and the target folder that holds each one's entry point.
PRODUCTS = {'WorkspaceApp': 'AppMain', 'SwitchboardBridge': 'BridgeApp'}
CHANGED_FILTER = re.compile(r'^\(\?:\^\|\[/\.\]\)\(\?:([A-Za-z0-9_|]+)\)\\\.swift:$')
TAGGED_PATTERN = re.compile(r'^\^(' + '|'.join(TEST_TARGETS) + r')\\\.')
# Swift comments and string literals, blanked before the tag scan so their parentheses and words do not count.
SWIFT_TEXT = re.compile(r'#""".*?"""#|""".*?"""|#"[^\n]*?"#|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/', re.S)
SWIFT_TYPE = r'\b(?:struct|class|actor|enum|extension)\s+(\w+)'
RETRY_LIMIT = 8
# The limits and locks shared by every checkout, worktree and project.
CACHES = host_resources.default_caches_dir()
DIAGNOSTIC_REPORTS_DIR = Path('/Library/Logs/DiagnosticReports')
LAST_FIXTURE_FILE = Path.home() / 'Library/Caches/Switchboard/last-fixture.txt'
SYSPOLICYD_CRASH_THRESHOLD = 3
SYSPOLICYD_CRASH_WINDOW_SECONDS = 3600


def format_fixture_display(raw):
    cleaned = ''.join(ch for ch in raw if ord(ch) >= 32 and ch != '\x7f').strip()
    if not cleaned:
        return None
    if cleaned.startswith('/'):
        parts = [part for part in cleaned.split('/') if part]
        if len(parts) >= 3 and parts[-2] == 'MacOS':
            display = '/'.join(parts[-3:])
        elif len(parts) >= 2:
            display = '/'.join(parts[-2:])
        else:
            display = cleaned
    else:
        display = cleaned
    return display[:159] + '…' if len(display) > 160 else display


def read_last_fixture(fixture_file=None):
    target = Path(fixture_file or os.environ.get('SWITCHBOARD_LAST_FIXTURE_FILE') or LAST_FIXTURE_FILE)
    try:
        data = target.read_bytes()
        if len(data) > 4096:
            return None
        return format_fixture_display(data.decode('utf-8', 'replace'))
    except OSError:
        return None


def recent_syspolicyd_crashes(reports_dir=None, now=None, window=SYSPOLICYD_CRASH_WINDOW_SECONDS):
    folder = Path(reports_dir or os.environ.get('SWITCHBOARD_DIAGNOSTIC_REPORTS_DIR') or DIAGNOSTIC_REPORTS_DIR)
    cutoff = (time.time() if now is None else now) - window
    crashes = []
    try:
        with os.scandir(folder) as entries:
            for entry in entries:
                if not (entry.name.startswith('syspolicyd-') and entry.name.endswith('.ips')):
                    continue
                try:
                    info = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if info.st_mtime >= cutoff:
                    crashes.append((info.st_mtime, entry.name))
    except OSError:
        return []
    crashes.sort()
    return [name for _, name in crashes]


def check_host_health(reports_dir=None, fixture_file=None, now=None):
    """Refuse new builds and test runs when syspolicyd is in a crash loop (3+ crashes in 1 hour)."""
    if os.environ.get('SWITCHBOARD_IGNORE_HOST_HEALTH') == '1':
        return
    crashes = recent_syspolicyd_crashes(reports_dir=reports_dir, now=now)
    if len(crashes) < SYSPOLICYD_CRASH_THRESHOLD:
        return
    fixture = read_last_fixture(fixture_file=fixture_file) or 'none recorded'
    raise SystemExit(
        f'Host health hold: syspolicyd crashed {len(crashes)} times in the last hour '
        f'(threshold: {SYSPOLICYD_CRASH_THRESHOLD}). Pausing new builds and test runs. '
        f'Last launched fixture: {fixture}.'
    )


def take_build_lock(app_build=False):
    """The locks for one task: a heavy slot and this checkout, for the app build also the only app build of this Mac."""
    weight = host_resources.load_config(CACHES)['fullAppBuildSlotWeight'] if app_build else 1
    return host_locks.HoldContext(weight, ROOT, app_build, kind='app-build' if app_build else 'swift-task', caches_dir=CACHES)


def run(args):
    process = Child.start(args)
    if process.wait() != 0:
        raise subprocess.CalledProcessError(process.returncode, process.args)


def run_logged(args, verbose, log):
    """Run a test-task command, keeping the full output in LOG and printing a compact view."""
    args = [str(x) for x in args]
    log.write('$ ' + ' '.join(args) + '\n')
    log.flush()
    process = Child.start(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
    shown = 0
    failed = set()
    ran_tests = False
    saw_zero = False
    for line in process.stdout:
        log.write(line)
        if match := FAILED_TEST.search(line):
            failed.add(match[1])
        if RAN_TESTS.search(line):
            ran_tests = True
        elif 'No matching test cases were run' in line or 'Test run with 0 tests' in line:
            saw_zero = True
        if verbose:
            print(line, end='', flush=True)
        elif SHOWN.search(line):
            shown += 1
            if shown <= SHOWN_LIMIT:
                print(re.sub(r'\x1b\[[0-9;]*m', '', line).rstrip()[:400], flush=True)
            elif shown == SHOWN_LIMIT + 1:
                print(f'... more failures in {LOG.relative_to(ROOT)}', flush=True)
    log.flush()
    if process.wait() != 0:
        error = subprocess.CalledProcessError(process.returncode, args)
        error.failed_tests = failed
        raise error
    return ran_tests or not saw_zero


def run_tests(execute, command, filters, serial=False, skips=()):
    """Run tests once; retry only the failed test functions once, serially, and say so.

    Some process-based fixtures have fixed deadlines that a fully parallel run can
    exceed. A serial pass separates that from a real regression without
    rerunning the whole suite.
    """
    skip_flags = [x for value in skips for x in ('--skip', value)]
    flags = [x for value in filters for x in ('--filter', value)] + skip_flags + (['--no-parallel'] if serial else [])
    # Tests that build a default WorkspaceModel would otherwise create files in the user's real data folder.
    # Opt-in live tests that need the real Codex home can set SWITCHBOARD_DATA_ROOT themselves.
    if 'SWITCHBOARD_DATA_ROOT' not in os.environ:
        # The app keeps its sandbox and cache folders beside the data folder, so each run needs its own parent.
        data_root = Path(tempfile.mkdtemp(prefix='switchboard-test-')) / 'Switchboard'
        data_root.mkdir(mode=0o700)
        os.environ['SWITCHBOARD_DATA_ROOT'] = str(data_root)
    try:
        execute(command + flags)
        return
    except subprocess.CalledProcessError as error:
        failed = sorted(getattr(error, 'failed_tests', ()))
        if serial or not failed or len(failed) > RETRY_LIMIT:
            raise
        original = error
    print(f'Retrying {len(failed)} failed test(s) once, serially: {", ".join(failed)}', flush=True)
    # Top-level tests use `Module.test()`, while tests inside a @Suite use `Module.Suite/test()`.
    retry = ['--filter', r'[./](?:' + '|'.join(failed) + r')\(', '--no-parallel'] + skip_flags
    if execute(command + retry) is False:
        raise original
    print(f'FLAKY (failed in parallel, passed serially): {", ".join(failed)}. '
          'Not a regression in the tested code; do not rerun the suite. Report it.', flush=True)


def clone(source, destination):
    """Copy as an APFS clone (no data written); fall back to a plain copy on other volumes."""
    Path(destination).unlink(missing_ok=True)
    if subprocess.run(['cp', '-c', '-p', str(source), str(destination)], capture_output=True).returncode != 0:
        shutil.copy2(source, destination)


def capture(args):
    return subprocess.run([str(x) for x in args], check=True, capture_output=True, text=True).stdout.strip()


def sources(folder):
    return sorted((ROOT / folder).rglob('*.swift'))


def tagged_test_patterns(tag, tests_root=None):
    """Return test ID regexes for every @Test and @Suite tagged `.tag`; Swift 6.4 has no command-line tag filter.

    Relies on the repository's formatting: top-level declarations start in column 0, suite members are indented.
    """
    patterns = []
    for target in TEST_TARGETS:
        for path in sorted((Path(tests_root or ROOT / 'Tests') / target).glob('*.swift')):
            text = SWIFT_TEXT.sub(lambda match: re.sub(r'[^\n]', ' ', match[0]), path.read_text())
            for attribute in re.finditer(r'@(Test|Suite)\s*\(', text):
                depth, end = 1, attribute.end()
                while depth and end < len(text):
                    depth += {'(': 1, ')': -1}.get(text[end], 0)
                    end += 1
                if not re.search(r'\.tags\s*\([^()]*\.' + tag + r'\b', text[attribute.end():end]):
                    continue
                kind = attribute[1]
                declaration = re.compile(r'[^{}]*?' + (r'\bfunc\s+(\w+)' if kind == 'Test' else SWIFT_TYPE)).match(text, end)
                if not declaration:
                    raise RuntimeError(f'Cannot read the .{tag} @{kind} in {path.name}:{text.count(chr(10), 0, attribute.start()) + 1}')
                scope = ''
                if text[text.rfind('\n', 0, attribute.start()) + 1].isspace():
                    enclosing = re.findall(r'^[^\s{}][^{}\n]*?' + SWIFT_TYPE + r'|^' + SWIFT_TYPE, text[:attribute.start()], re.M)
                    if not enclosing:
                        raise RuntimeError(f'Cannot find the suite of {declaration[1]} in {path.name}')
                    scope = (enclosing[-1][0] or enclosing[-1][1]) + r'/(?:\w+/)*'
                patterns.append(rf'^{target}\.{scope}{declaration[1]}' + (r'\(' if kind == 'Test' else '/'))
    return patterns


def targets_for_filters(filters):
    """Return the subset of TEST_TARGETS needed for `filters`, or all targets if ambiguous."""
    if not filters:
        return TEST_TARGETS
    stem_to_target = {
        path.stem: target
        for target in TEST_TARGETS
        for path in (ROOT / 'Tests' / target).glob('*.swift')
    }
    needed = set()
    for value in filters:
        if value in stem_to_target:
            needed.add(stem_to_target[value])
            continue
        if value in TEST_TARGETS:
            needed.add(value)
            continue
        if match := CHANGED_FILTER.fullmatch(value):
            stems = match[1].split('|')
            if all(stem in stem_to_target for stem in stems):
                needed.update(stem_to_target[stem] for stem in stems)
                continue
        if match := TAGGED_PATTERN.match(value):
            needed.add(match[1])
            continue
        prefix = value.split('.', 1)[0]
        if '.' in value and prefix in TEST_TARGETS:
            needed.add(prefix)
            continue
        return TEST_TARGETS
    return tuple(target for target in TEST_TARGETS if target in needed) or TEST_TARGETS


def build_only_targets(targets, filters, changed):
    """Test targets that `--build-only` compiles; an explicit --target wins. `changed` holds the files of --changed."""
    if targets:
        return tuple(target for target in TEST_TARGETS if target in targets)
    # No test target depends on an executable target; only the build of everything compiles it.
    if any(path.startswith(tuple(f'Sources/{target}/' for target in PRODUCTS.values())) for path in changed):
        return TEST_TARGETS
    needed = set(targets_for_filters(filters))
    # AppCoreTests alone would pass without compiling a changed AppUI file.
    if any(path.startswith('Sources/AppUI/') for path in changed):
        needed.add('AppUITests')
    return tuple(target for target in TEST_TARGETS if target in needed)


def test_build_command(swift, sdk, targets, flags):
    """Compile one test target, or everything when more than one is needed."""
    selection = ['--target', targets[0]] if len(targets) == 1 else ['--build-tests']
    return [swift, 'build', '--sdk', sdk] + selection + ['--force-resolved-versions'] + flags


def check_pinned_dependency():
    """The direct compile uses the SwiftPM checkout of TOMLDecoder; refuse any other revision or local edits."""
    resolved = json.loads((ROOT / 'Package.resolved').read_text())
    pins = resolved['pins']
    if len(pins) != 1 or pins[0]['identity'] != 'tomldecoder' or pins[0]['state']['version'] != '0.4.5':
        raise RuntimeError('Dependency graph changed. Update the direct build recipe or repair SwiftPM.')
    dependency = ROOT / '.build/checkouts/TOMLDecoder'
    if not dependency.is_dir():
        raise RuntimeError('Pinned TOMLDecoder checkout missing. Restore SwiftPM and run swift package resolve first.')
    if capture(['git', '-C', dependency, 'rev-parse', 'HEAD']) != pins[0]['state']['revision'] or capture(['git', '-C', dependency, 'status', '--porcelain']):
        raise RuntimeError('TOMLDecoder checkout must be clean and match Package.resolved.')


def direct_modules(task, product):
    """The library modules of a direct compile, dependencies first, and their linker flags, dependents first."""
    if product == 'SwitchboardBridge':
        names = ['SwitchboardShared', 'BridgeCore']
    else:
        names = ['AgentContract', 'FringeProtocol', 'SwitchboardShared', 'AppCore', 'CodexAdapter', 'ClaudeAdapter', 'ACPAdapter',
                 'AppTranscript', 'DirectRemote', 'AppUI']
        if task != 'build':
            names = ['TOMLDecoder'] + names + ['BridgeCore']
    folders = {'TOMLDecoder': '.build/checkouts/TOMLDecoder/Sources/TOMLDecoder'}
    return [(name, folders.get(name, f'Sources/{name}')) for name in names], [f'-l{name}' for name in reversed(names)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('task', choices=['build', 'test'])
    parser.add_argument('--direct', action='store_true', help='Explicitly exercise the direct compiler fallback')
    parser.add_argument('--filter', action='append', default=[], help='Swift Testing filter regex (repeatable); a test file name such as QueueTests selects that file')
    parser.add_argument('--target', action='append', default=[], choices=TEST_TARGETS,
                        help='Only this test target (repeatable); together with --filter or --changed it needs --build-only')
    parser.add_argument('--build-only', action='store_true',
                        help='With test: compile the test targets that --target, --filter or --changed select (default: all) and run nothing')
    parser.add_argument('--changed', action='store_true', help='Run only test files affected by changes relative to --base (heuristic)')
    parser.add_argument('--base', default='HEAD', help='Git revision for --changed (default: HEAD, i.e. uncommitted changes)')
    parser.add_argument('--paths', nargs='+', default=None, metavar='PATH',
                        help="With --changed: only these files or folders (the task's own), not other chats' edits in the tree")
    tagged = parser.add_mutually_exclusive_group()
    tagged.add_argument('--critical', action='store_true', help='Run only tests tagged .critical')
    tagged.add_argument('--quarantine', action='store_true', help='Run only tests tagged .quarantine')
    parser.add_argument('--include-quarantine', action='store_true', help='Do not skip tests tagged .quarantine')
    parser.add_argument('--verbose', action='store_true', help='Stream full test output instead of failures and the summary')
    parser.add_argument('--app-build', action='store_true',
                        help='With build: the full app build of scripts/build-app.sh; one at a time on this Mac, with more heavy slots')
    parser.add_argument('--product', choices=tuple(PRODUCTS), default='WorkspaceApp',
                        help='With build: the executable to build (default: the app); SwitchboardBridge is the MacBook menu-bar helper')
    parser.add_argument('--release', action='store_true',
                        help='Build the app optimized (releases, packaging, performance probes). The everyday build is debug: '
                             'incremental per file and sharing its build products with the debug test build')
    args = parser.parse_args()
    tag = 'critical' if args.critical else 'quarantine' if args.quarantine else None
    if args.task != 'test' and (args.build_only or args.target):
        parser.error('--build-only and --target need the test task')
    if args.task != 'build' and args.app_build:
        parser.error('--app-build needs the build task')
    if args.product != 'WorkspaceApp' and (args.task != 'build' or args.app_build):
        parser.error(f'--product {args.product} needs the build task without --app-build')
    if tag and (args.task != 'test' or args.filter or args.changed or args.target):
        parser.error(f'--{tag} selects tests by itself; do not combine it with build, --filter, --target or --changed')
    if args.target and not args.build_only and (args.filter or args.changed):
        parser.error('--target with --filter or --changed needs --build-only')
    Child.handle_signals()
    filters = tagged_test_patterns(tag) if tag else list(args.filter)
    if not args.build_only:
        filters += [rf'^{target}\.' for target in args.target]
    if tag and not filters:
        if args.critical:
            raise RuntimeError('No tests tagged .critical.')
        print('No tests tagged .quarantine.')
        return
    skips = [] if args.task != 'test' or args.quarantine or args.include_quarantine else tagged_test_patterns('quarantine')
    os.chdir(ROOT)
    check_host_health()
    with take_build_lock(args.app_build) as hold, Child.limits(hold):
        os.environ.update(hold.environment())
        run_task(args, filters, skips, hold.build_jobs)


def run_task(args, filters, skips, build_jobs):
    OUT.mkdir(parents=True, exist_ok=True)
    changed = []
    if args.changed:
        from affected_tests import changed_files, select
        stems, reason = select(args.base, args.paths)
        if args.build_only:
            changed = changed_files(args.base, args.paths)
        if stems == [] and args.build_only:
            # A change that no test names still has to compile.
            print(f'Selection: no affected test files ({reason}).', flush=True)
        elif stems == []:
            print(f'NO TESTS RUN: {reason}. Use --base REV for committed changes or omit --changed for the full suite.')
            return
        elif stems is None:
            print(f'Selection: full suite ({reason}).', flush=True)
        else:
            print(f'Selection: {reason}: {", ".join(stems)}', flush=True)
            filters.append(r'(?:^|[/.])(?:' + '|'.join(stems) + r')\.swift:')
    if args.task == 'test':
        log = LOG.open('w')
        verbose = args.verbose
        execute = lambda command: run_logged(command, verbose, log)
    else:
        execute = run
    # Compiler macro plugins also create a sandbox, independently of SwiftPM.
    macro_flags = ['-Xfrontend', '-disable-sandbox'] if os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX') == '1' else []
    compiler = capture(['xcrun', '--find', 'swiftc'])
    swift = capture(['xcrun', '--find', 'swift'])
    developer = Path(capture(['xcode-select', '-p']))
    version = capture([compiler, '--version'])
    target = platform.machine() + '-apple-macosx14.0'
    candidates = [Path(os.environ.get('SWITCHBOARD_SDK', capture(['xcrun', '--show-sdk-path'])))]
    if 'SWITCHBOARD_SDK' not in os.environ:
        sdk_dirs = [developer / 'SDKs', developer / 'Platforms/MacOSX.platform/Developer/SDKs']
        installed = [p for folder in sdk_dirs for p in folder.glob('MacOSX[0-9]*.sdk')]
        candidates += sorted(installed, key=lambda p: tuple(map(int, re.findall(r'\d+', p.name))), reverse=True)
    seen = set()
    sdk = None
    with tempfile.TemporaryDirectory(prefix='sdk-probe-', dir=OUT) as tmp:
        probe = Path(tmp) / 'Probe.swift'
        probe.write_text('import Foundation\nimport SwiftUI\nimport AppKit\n'
                         'struct SDKProbe: View {\n'
                         '  @State private var value = false\n'
                         '  var body: some View { Text(value ? "yes" : "no") }\n'
                         '}\n')
        for candidate in candidates:
            candidate = candidate.resolve()
            if candidate in seen:
                continue
            seen.add(candidate)
            result = subprocess.run([compiler, '-sdk', str(candidate), '-target', target, '-typecheck'] + macro_flags + [str(probe)], capture_output=True, text=True)
            if result.returncode == 0:
                sdk = candidate
                break
            print(f'SDK incompatible: {candidate}', file=sys.stderr)
            (OUT / 'sdk-probe-error.log').write_text(result.stderr)
    if sdk is None:
        raise RuntimeError('No compatible SDK. See .build/local-build/sdk-probe-error.log. Install a matching Xcode/Command Line Tools release or set SWITCHBOARD_SDK.')
    configuration = 'release' if args.release else 'debug'
    if args.task == 'build' or args.verbose:
        print(f'Compiler: {version}\nSDK: {sdk}' + (f'\nConfiguration: {configuration}' if args.task == 'build' else ''), flush=True)
    if args.task == 'test':
        log.write(f'Compiler: {version}\nSDK: {sdk}\n')
    health = subprocess.run([swift, 'package', '--version'], capture_output=True, text=True)
    direct = args.direct or health.returncode != 0
    if health.returncode != 0:
        (OUT / 'swiftpm-error.log').write_text(health.stdout + health.stderr)
        print('SwiftPM cannot start; using direct compilation. Diagnostic: .build/local-build/swiftpm-error.log', flush=True)
    # Full Xcode keeps testing frameworks in the macOS platform; CLT uses
    # Library/Developer. Keep framework and runtime paths from the same layout.
    testing_layouts = [
        (developer / 'Platforms/MacOSX.platform/Developer/Library/Frameworks',
         developer / 'Platforms/MacOSX.platform/Developer/usr/lib'),
        (developer / 'Library/Developer/Frameworks',
         developer / 'Library/Developer/usr/lib'),
    ]
    frameworks, testing_libraries = next(
        (layout for layout in testing_layouts if (layout[0] / 'Testing.framework').is_dir()),
        testing_layouts[0],
    )
    has_testing_framework = (frameworks / 'Testing.framework').is_dir()
    test_flags = list(macro_flags)
    if has_testing_framework:
        test_flags += ['-F', str(frameworks), '-Xlinker', '-rpath', '-Xlinker', str(frameworks), '-Xlinker', '-rpath', '-Xlinker', str(testing_libraries)]
    macros = Path(compiler).parent.parent / 'lib/swift/host/plugins/testing'
    if macros.is_dir():
        test_flags += ['-plugin-path', str(macros)]
    if args.task == 'test':
        with tempfile.TemporaryDirectory(prefix='testing-probe-', dir=OUT) as tmp:
            probe = Path(tmp) / 'TestingProbe.swift'
            probe.write_text('import Testing\n@Test func toolchainProbe() { #expect(true) }\n')
            result = subprocess.run([compiler, '-sdk', str(sdk), '-target', target, '-typecheck'] + test_flags + [str(probe)], capture_output=True, text=True)
            if result.returncode != 0:
                (OUT / 'testing-probe-error.log').write_text(result.stdout + result.stderr)
                raise RuntimeError('Swift Testing framework/macros are incompatible with this toolchain. Tests did not run. Install a matching Command Line Tools or Xcode release; see guides/building.md and .build/local-build/testing-probe-error.log.')
    # Swift Testing flags for SwiftPM; the debug app build passes them too (see the build task).
    test_swiftpm_flags = []
    if macros.is_dir():
        test_swiftpm_flags += ['-Xswiftc', '-plugin-path', '-Xswiftc', macros]
    if has_testing_framework:
        test_swiftpm_flags += ['-Xswiftc', '-F', '-Xswiftc', frameworks, '-Xlinker', '-F', '-Xlinker', frameworks, '-Xlinker', '-rpath', '-Xlinker', frameworks, '-Xlinker', '-rpath', '-Xlinker', testing_libraries]
    # Agents never read the index store; it is rewritten on every compile. Opt in with SWITCHBOARD_INDEX_STORE=1.
    index_flags = [] if os.environ.get('SWITCHBOARD_INDEX_STORE') == '1' else ['--disable-index-store']
    # Under Switchboard's external boundary (nono) SwiftPM cannot start its own nested sandbox for manifests and plugins.
    if os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX') == '1':
        index_flags = index_flags + ['--disable-sandbox'] + [arg for flag in macro_flags for arg in ('-Xswiftc', flag)]
    jobs_flag = ['-j', str(build_jobs)]
    index_flags = index_flags + jobs_flag
    if not direct:
        # A source/build/test failure must fail, never trigger a fallback or reuse an old binary.
        if args.task == 'build':
            # A debug app build passes the test build's compiler and linker flags, so both share one build directory and
            # an edit is compiled once for the app and the tests.
            shared = [] if args.release else test_swiftpm_flags
            command = [swift, 'build', '--sdk', sdk, '-c', configuration, '--product', args.product, '--force-resolved-versions'] + index_flags + shared
            run(command)
            bin_path = capture([swift, 'build', '--sdk', sdk, '-c', configuration, '--show-bin-path'] + index_flags + shared)
            clone(Path(bin_path) / args.product, OUT / args.product)
        elif args.build_only:
            required_targets = build_only_targets(args.target, filters, changed)
            execute(test_build_command(swift, sdk, required_targets, index_flags + test_swiftpm_flags))
            print(f'BUILD ONLY: {", ".join(required_targets)} compiled; no tests ran.', flush=True)
        else:
            required_targets = targets_for_filters(filters)
            testing_helper = Path(swift).parent.parent / 'libexec/swift/pm/swiftpm-testing-helper'
            ran_single_target = False
            if len(required_targets) == 1 and testing_helper.is_file():
                target_name = required_targets[0]
                execute(test_build_command(swift, sdk, required_targets, index_flags + test_swiftpm_flags))
                bin_path = Path(capture([swift, 'build', '--sdk', sdk, '--show-bin-path'] + index_flags + test_swiftpm_flags))
                bundle = bin_path / f'{target_name}.xctest' / 'Contents/MacOS' / target_name
                if bundle.is_file():
                    command = [testing_helper, '--test-bundle-path', bundle, '--testing-library', 'swift-testing']
                    run_tests(execute, command, filters, serial=False, skips=skips)
                    ran_single_target = True
            if not ran_single_target:
                # Build all test bundles (with the same compiler/linker flags as the debug app build) so
                # swift test links every .xctest bundle and shares objects with build-app.sh.
                execute(test_build_command(swift, sdk, TEST_TARGETS, index_flags + test_swiftpm_flags))
                command = [swift, 'test', '--sdk', sdk, '--skip-build', '--disable-xctest', '--force-resolved-versions'] + index_flags + test_swiftpm_flags
                # Full-suite checks cover process fixtures with fixed deadlines; execute those serially.
                run_tests(execute, command, filters, serial=not filters, skips=skips)
    else:
        if args.product == 'WorkspaceApp':  # The bridge has no external dependency.
            check_pinned_dependency()
        # Rebuild all modules in an empty directory so compiler/SDK changes cannot reuse stale objects.
        with tempfile.TemporaryDirectory(prefix='compile-', dir=OUT) as tmp:
            work = Path(tmp)
            base = [compiler] + jobs_flag + macro_flags + ['-sdk', sdk, '-swift-version', '6', '-package-name', 'switchboard', '-target', target, '-parse-as-library', '-I', work, '-L', work]
            base += ['-O'] if args.task == 'build' and args.release else ['-Onone', '-enable-testing']
            sqlite = ['-I', ROOT / 'Sources/CSQLite']
            modules, libraries = direct_modules(args.task, args.product)
            for name, folder in modules:
                if args.task == 'build' or args.verbose:
                    print(f'Compiling {name}', flush=True)
                # Without SQLite's module map these fail to compile as soon as they import AppCore.
                includes = [] if name in ('SwitchboardShared', 'BridgeCore') else sqlite
                execute(base + includes + ['-emit-library', '-static', '-emit-module', '-module-name', name, '-emit-module-path', work / (name + '.swiftmodule'), '-o', work / ('lib' + name + '.a')] + sources(folder))
            if args.task == 'build':
                entry = PRODUCTS[args.product]
                includes = sqlite if args.product == 'WorkspaceApp' else []
                run(base + includes + ['-module-name', entry] + sources(f'Sources/{entry}') + libraries + ['-o', work / args.product])
                clone(work / args.product, OUT / args.product)
            else:
                base += sqlite
                execute(base + test_flags + ['-emit-library', '-static', '-emit-module', '-module-name', 'TestSupport', '-emit-module-path', work / 'TestSupport.swiftmodule', '-o', work / 'libTestSupport.a'] + sources('Tests/TestSupport'))
                execute(base + test_flags + ['-emit-library', '-static', '-emit-module', '-module-name', 'AppCoreTests', '-emit-module-path', work / 'AppCoreTests.swiftmodule', '-o', work / 'libAppCoreTests.a'] + sources('Tests/AppCoreTests'))
                execute(base + test_flags + ['-emit-library', '-static', '-emit-module', '-module-name', 'AppUITests', '-emit-module-path', work / 'AppUITests.swiftmodule', '-o', work / 'libAppUITests.a'] + sources('Tests/AppUITests'))
                if args.build_only:
                    print('BUILD ONLY: all test targets compiled; no tests ran.', flush=True)
                    return
                runner = work / 'Runner.swift'
                # New Testing releases also expose a CInt-returning overload. Keep
                # the process-exiting entry point, including its failing exit status.
                runner.write_text('import Testing\n@main struct Runner { static func main() async { let _: Never = await Testing.__swiftPMEntryPoint() } }\n')
                execute(base + test_flags + [runner, '-Xlinker', '-force_load', '-Xlinker', work / 'libAppCoreTests.a', '-Xlinker', '-force_load', '-Xlinker', work / 'libAppUITests.a', '-lTestSupport'] + libraries + ['-o', work / 'Tests'])
                run_tests(execute, [work / 'Tests'], filters, serial=not filters, skips=skips)
    if args.task == 'build':
        digest = hashlib.sha256()
        browser_resources = [ROOT / 'BrowserRuntime' / name for name in
                             ('server.py', 'broker.py', 'assist.py', 'transport.py', 'chrome_host.py', 'profiles.py', 'cdp.py', 'page_input.py', 'install.py', 'cards.js', 'page_read.js', 'page_tree.js', 'runtime.lock.json', 'README.md')]
        funes_resources = [ROOT / 'FunesRuntime' / name for name in ('server.py', 'install.py', 'runtime.lock.json', 'README.md')]
        inputs = sorted([ROOT / 'Package.swift', ROOT / 'Package.resolved', ROOT / 'app-identity.json', ROOT / 'scripts/app_identity.py'] + list((ROOT / 'Sources').rglob('*')) + list((ROOT / 'Skills').rglob('*')) + list((ROOT / '.agents/skills/cross-review').rglob('*')) + browser_resources + funes_resources + sorted((ROOT / 'ChatDirectoryRuntime').glob('*.py')) + [ROOT / 'MailRuntime/server.py'])
        if args.product == 'SwitchboardBridge':
            inputs = [ROOT / 'Package.swift'] + [path for folder in ('BridgeApp', 'BridgeCore', 'SwitchboardShared') for path in sources(f'Sources/{folder}')]
        for path in inputs:
            if path.is_file():
                digest.update(str(path.relative_to(ROOT)).encode() + b'\0' + path.read_bytes())
        info = 'bridge-build-info.json' if args.product == 'SwitchboardBridge' else 'build-info.json'
        (OUT / info).write_text(json.dumps({'builtAt': datetime.datetime.now(datetime.timezone.utc).isoformat(), 'compiler': version, 'sdk': str(sdk), 'backend': 'swiftc' if direct else 'SwiftPM', 'configuration': configuration, 'sourceSHA256': digest.hexdigest()}, indent=2) + '\n')


if __name__ == '__main__':
    try:
        main()
    except host_locks.LockBusy as error:
        print(f'Not started: {error}', file=sys.stderr)
        sys.exit(host_locks.EXIT_BUSY)
    except subprocess.CalledProcessError as error:
        if LOG.exists() and sys.argv[1:2] == ['test']:
            sys.exit(f'FAILED (exit {error.returncode}). Full log: {LOG.relative_to(ROOT)} — read it instead of rerunning.')
        sys.exit(str(error))
    except RuntimeError as error:
        sys.exit(str(error))
