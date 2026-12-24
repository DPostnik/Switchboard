#!/usr/bin/env python3
"""Prefer SwiftPM; support the locally broken CLT installation without changing it."""
import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / '.build/local-build'
LOG = OUT / 'test-last.log'
# Lines worth showing in compact test output; everything goes to LOG.
SHOWN = re.compile(r'error:|fatal error|✘|Test run with|Expectation failed|recorded an issue|Fatal|Crash|signal [0-9]|exited with')
SHOWN_LIMIT = 60
FAILED_TEST = re.compile(r'✘ Test (\w+)\(.*\) (?:with \d+ test cases? )?failed after')
RAN_TESTS = re.compile(r'Test run with [1-9]\d* tests?')
TEST_TARGETS = ('ContextCoreTests', 'ContextDeskTests')
CHANGED_FILTER = re.compile(r'^\(\?:\^\|\[/\.\]\)\(\?:([A-Za-z0-9_|]+)\)\\\.swift:$')
TAGGED_PATTERN = re.compile(r'^\^(' + '|'.join(TEST_TARGETS) + r')\\\.')
# Swift comments and string literals, blanked before the tag scan so their parentheses and words do not count.
SWIFT_TEXT = re.compile(r'#""".*?"""#|""".*?"""|#"[^\n]*?"#|"(?:\\.|[^"\\\n])*"|//[^\n]*|/\*.*?\*/', re.S)
SWIFT_TYPE = r'\b(?:struct|class|actor|enum|extension)\s+(\w+)'
RETRY_LIMIT = 8
# Shared by every checkout, worktree and project (see the shared AGENTS.md): heavy builds
# and test runs execute one at a time, which limits peak memory, swap and SSD writes.
BUILD_LOCK = Path.home() / 'Library/Caches/Switchboard/build.lock'


def take_build_lock():
    """Hold the shared build lock until this process exits; the kernel releases it on any exit."""
    BUILD_LOCK.parent.mkdir(parents=True, exist_ok=True)
    handle = BUILD_LOCK.open('a')
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print(f'Waiting for another build or test run ({BUILD_LOCK})...', flush=True)
        fcntl.flock(handle, fcntl.LOCK_EX)
    return handle


def run(args, **kwargs):
    return subprocess.run([str(x) for x in args], check=True, **kwargs)


def run_logged(args, verbose, log):
    """Run a test-task command, keeping the full output in LOG and printing a compact view."""
    args = [str(x) for x in args]
    log.write('$ ' + ' '.join(args) + '\n')
    log.flush()
    process = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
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
    # Tests that build a default DeskModel would otherwise create files in the user's real data folder.
    # Opt-in live tests that need the real Codex home can set SWITCHBOARD_DATA_ROOT themselves.
    if 'SWITCHBOARD_DATA_ROOT' not in os.environ:
        os.environ['SWITCHBOARD_DATA_ROOT'] = tempfile.mkdtemp(prefix='switchboard-test-data-')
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
    return run(args, capture_output=True, text=True).stdout.strip()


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('task', choices=['build', 'test'])
    parser.add_argument('--direct', action='store_true', help='Explicitly exercise the direct compiler fallback')
    parser.add_argument('--filter', action='append', default=[], help='Swift Testing filter regex (repeatable); a test file name such as QueueTests selects that file')
    parser.add_argument('--changed', action='store_true', help='Run only test files affected by changes relative to --base (heuristic)')
    parser.add_argument('--base', default='HEAD', help='Git revision for --changed (default: HEAD, i.e. uncommitted changes)')
    parser.add_argument('--paths', nargs='+', default=None, metavar='PATH',
                        help="With --changed: only these files or folders (the task's own), not other chats' edits in the tree")
    tagged = parser.add_mutually_exclusive_group()
    tagged.add_argument('--critical', action='store_true', help='Run only tests tagged .critical')
    tagged.add_argument('--quarantine', action='store_true', help='Run only tests tagged .quarantine')
    parser.add_argument('--include-quarantine', action='store_true', help='Do not skip tests tagged .quarantine')
    parser.add_argument('--verbose', action='store_true', help='Stream full test output instead of failures and the summary')
    parser.add_argument('--release', action='store_true',
                        help='Build the app optimized (releases, packaging, performance probes). The everyday build is debug: '
                             'incremental per file and sharing its build products with the debug test build')
    args = parser.parse_args()
    tag = 'critical' if args.critical else 'quarantine' if args.quarantine else None
    if tag and (args.task != 'test' or args.filter or args.changed):
        parser.error(f'--{tag} selects tests by itself; do not combine it with build, --filter or --changed')
    filters = tagged_test_patterns(tag) if tag else list(args.filter)
    if tag and not filters:
        if args.critical:
            raise RuntimeError('No tests tagged .critical.')
        print('No tests tagged .quarantine.')
        return
    skips = [] if args.task != 'test' or args.quarantine or args.include_quarantine else tagged_test_patterns('quarantine')
    os.chdir(ROOT)
    lock = take_build_lock()  # noqa: F841 - kept open for the whole task
    OUT.mkdir(parents=True, exist_ok=True)
    if args.changed:
        from affected_tests import select
        stems, reason = select(args.base, args.paths)
        if stems == []:
            print(f'NO TESTS RUN: {reason}. Use --base REV for committed changes or omit --changed for the full suite.')
            return
        if stems is None:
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
    if not direct:
        # A source/build/test failure must fail, never trigger a fallback or reuse an old binary.
        if args.task == 'build':
            # A debug app build passes the test build's compiler and linker flags, so both share one build directory and
            # an edit is compiled once for the app and the tests.
            shared = [] if args.release else test_swiftpm_flags
            command = [swift, 'build', '--sdk', sdk, '-c', configuration, '--product', 'ContextDesk', '--force-resolved-versions'] + index_flags + shared
            run(command)
            bin_path = capture([swift, 'build', '--sdk', sdk, '-c', configuration, '--show-bin-path'] + index_flags + shared)
            clone(Path(bin_path) / 'ContextDesk', OUT / 'ContextDesk')
        else:
            required_targets = targets_for_filters(filters)
            testing_helper = Path(swift).parent.parent / 'libexec/swift/pm/swiftpm-testing-helper'
            ran_single_target = False
            if len(required_targets) == 1 and testing_helper.is_file():
                target_name = required_targets[0]
                build_target = [swift, 'build', '--sdk', sdk, '--target', target_name, '--force-resolved-versions'] + index_flags + test_swiftpm_flags
                execute(build_target)
                bin_path = Path(capture([swift, 'build', '--sdk', sdk, '--show-bin-path'] + index_flags + test_swiftpm_flags))
                bundle = bin_path / f'{target_name}.xctest' / 'Contents/MacOS' / target_name
                if bundle.is_file():
                    command = [testing_helper, '--test-bundle-path', bundle, '--testing-library', 'swift-testing']
                    run_tests(execute, command, filters, serial=False, skips=skips)
                    ran_single_target = True
            if not ran_single_target:
                # Build all test bundles (with the same compiler/linker flags as the debug app build) so
                # swift test links every .xctest bundle and shares objects with build-app.sh.
                build_tests = [swift, 'build', '--sdk', sdk, '--build-tests', '--force-resolved-versions'] + index_flags + test_swiftpm_flags
                execute(build_tests)
                command = [swift, 'test', '--sdk', sdk, '--skip-build', '--disable-xctest', '--force-resolved-versions'] + index_flags + test_swiftpm_flags
                # Full-suite checks cover process fixtures with fixed deadlines; execute those serially.
                run_tests(execute, command, filters, serial=not filters, skips=skips)
    else:
        resolved = json.loads((ROOT / 'Package.resolved').read_text())
        pins = resolved['pins']
        if len(pins) != 1 or pins[0]['identity'] != 'tomldecoder' or pins[0]['state']['version'] != '0.4.5':
            raise RuntimeError('Dependency graph changed. Update the direct build recipe or repair SwiftPM.')
        dependency = ROOT / '.build/checkouts/TOMLDecoder'
        if not dependency.is_dir():
            raise RuntimeError('Pinned TOMLDecoder checkout missing. Restore SwiftPM and run swift package resolve first.')
        if capture(['git', '-C', dependency, 'rev-parse', 'HEAD']) != pins[0]['state']['revision'] or capture(['git', '-C', dependency, 'status', '--porcelain']):
            raise RuntimeError('TOMLDecoder checkout must be clean and match Package.resolved.')
        # Rebuild all modules in an empty directory so compiler/SDK changes cannot reuse stale objects.
        with tempfile.TemporaryDirectory(prefix='compile-', dir=OUT) as tmp:
            work = Path(tmp)
            base = [compiler] + macro_flags + ['-sdk', sdk, '-swift-version', '6', '-target', target, '-parse-as-library', '-I', work, '-I', ROOT / 'Sources/CSQLite', '-L', work]
            base += ['-O'] if args.task == 'build' and args.release else ['-Onone', '-enable-testing']
            modules = [('AgentContract', 'Sources/AgentContract'), ('FringeProtocol', 'Sources/FringeProtocol'), ('ContextCore', 'Sources/ContextCore'), ('CodexAdapter', 'Sources/CodexAdapter'), ('ClaudeAdapter', 'Sources/ClaudeAdapter'), ('ACPAdapter', 'Sources/ACPAdapter'), ('ContextTranscript', 'Sources/ContextTranscript'), ('ContextDesk', 'Sources/ContextDesk')]
            if args.task != 'build':
                modules.insert(2, ('TOMLDecoder', '.build/checkouts/TOMLDecoder/Sources/TOMLDecoder'))
            for name, folder in modules:
                if args.task == 'build' or args.verbose:
                    print(f'Compiling {name}', flush=True)
                execute(base + ['-emit-library', '-static', '-emit-module', '-module-name', name, '-emit-module-path', work / (name + '.swiftmodule'), '-o', work / ('lib' + name + '.a')] + sources(folder))
            libraries = ['-lContextDesk', '-lACPAdapter', '-lClaudeAdapter', '-lCodexAdapter', '-lContextTranscript', '-lContextCore', '-lAgentContract', '-lFringeProtocol']
            if args.task != 'build':
                libraries.append('-lTOMLDecoder')
            if args.task == 'build':
                run(base + ['-module-name', 'ContextDeskMain'] + sources('Sources/ContextDeskMain') + libraries + ['-o', work / 'ContextDesk'])
                clone(work / 'ContextDesk', OUT / 'ContextDesk')
            else:
                execute(base + test_flags + ['-emit-library', '-static', '-emit-module', '-module-name', 'TestSupport', '-emit-module-path', work / 'TestSupport.swiftmodule', '-o', work / 'libTestSupport.a'] + sources('Tests/TestSupport'))
                execute(base + test_flags + ['-emit-library', '-static', '-emit-module', '-module-name', 'ContextCoreTests', '-emit-module-path', work / 'ContextCoreTests.swiftmodule', '-o', work / 'libContextCoreTests.a'] + sources('Tests/ContextCoreTests'))
                execute(base + test_flags + ['-emit-library', '-static', '-emit-module', '-module-name', 'ContextDeskTests', '-emit-module-path', work / 'ContextDeskTests.swiftmodule', '-o', work / 'libContextDeskTests.a'] + sources('Tests/ContextDeskTests'))
                runner = work / 'Runner.swift'
                # New Testing releases also expose a CInt-returning overload. Keep
                # the process-exiting entry point, including its failing exit status.
                runner.write_text('import Testing\n@main struct Runner { static func main() async { let _: Never = await Testing.__swiftPMEntryPoint() } }\n')
                execute(base + test_flags + [runner, '-Xlinker', '-force_load', '-Xlinker', work / 'libContextCoreTests.a', '-Xlinker', '-force_load', '-Xlinker', work / 'libContextDeskTests.a', '-lTestSupport'] + libraries + ['-o', work / 'Tests'])
                run_tests(execute, [work / 'Tests'], filters, serial=not filters, skips=skips)
    if args.task == 'build':
        digest = hashlib.sha256()
        browser_resources = [ROOT / 'BrowserRuntime' / name for name in
                             ('server.py', 'broker.py', 'assist.py', 'transport.py', 'chrome_host.py', 'profiles.py', 'cdp.py', 'page_input.py', 'install.py', 'cards.js', 'page_read.js', 'page_tree.js', 'runtime.lock.json', 'README.md')]
        for path in sorted([ROOT / 'Package.swift', ROOT / 'Package.resolved'] + list((ROOT / 'Sources').rglob('*')) + list((ROOT / 'Skills').rglob('*')) + list((ROOT / '.agents/skills/cross-review').rglob('*')) + browser_resources + sorted((ROOT / 'ChatDirectoryRuntime').glob('*.py')) + [ROOT / 'MailRuntime/server.py']):
            if path.is_file():
                digest.update(str(path.relative_to(ROOT)).encode() + b'\0' + path.read_bytes())
        (OUT / 'build-info.json').write_text(json.dumps({'builtAt': datetime.datetime.now(datetime.timezone.utc).isoformat(), 'compiler': version, 'sdk': str(sdk), 'backend': 'swiftc' if direct else 'SwiftPM', 'configuration': configuration, 'sourceSHA256': digest.hexdigest()}, indent=2) + '\n')


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        if LOG.exists() and sys.argv[1:2] == ['test']:
            sys.exit(f'FAILED (exit {error.returncode}). Full log: {LOG.relative_to(ROOT)} — read it instead of rerunning.')
        sys.exit(str(error))
    except RuntimeError as error:
        sys.exit(str(error))
