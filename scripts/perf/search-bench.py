#!/usr/bin/env python3
"""Search latency benchmark: synthetic corpus plus a read-only COPY of the app's search and metadata databases.

Builds scripts/perf/SearchProbe.swift against the committed sources (git archive HEAD) in a throwaway package
copy with its own scratch directory, so neither Sources/, .build/ nor the installed app is touched. The live
database files are only read by `cp`; the probe opens the copies. Copies are deleted afterwards. The report
contains timings and counts only.

    python3 -I scripts/perf/search-bench.py docs/perf-2026-11-03/search-results.json
    python3 -I scripts/perf/search-bench.py out.json --no-real --chats 200 --messages 100
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent.parent
APP_DATA = Path.home() / 'Library/Application Support/Switchboard'
DATABASES = ['chat-index.sqlite', 'metadata.sqlite']
CACHE = Path(os.environ.get('SWITCHBOARD_PERF_CACHE', str(ROOT / '.build/perf-cache'))) / 'search-bench'

PROBE_TARGET = '''
package.targets.append(.executableTarget(name: "SearchProbe", dependencies: ["AgentContract", "ContextCore", "CSQLite"], path: "Probe"))
'''


def run(command, **kwargs):
    print('$', ' '.join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), check=True, **kwargs)


def sdk_path():
    info = ROOT / '.build/local-build/build-info.json'
    if info.is_file():
        return json.loads(info.read_text())['sdk']
    return subprocess.check_output(['xcrun', '--show-sdk-path'], text=True).strip()


def copy_databases(destination: Path):
    """cp of each database with its -wal/-shm; a torn copy fails quick_check on the copy and is copied again."""
    for name in DATABASES:
        source = APP_DATA / name
        if not source.is_file():
            continue
        for attempt in range(3):
            for suffix in ['', '-wal', '-shm']:
                target = destination / (name + suffix)
                target.unlink(missing_ok=True)
                if (APP_DATA / (name + suffix)).is_file():
                    shutil.copyfile(APP_DATA / (name + suffix), target)
                    os.chmod(target, 0o600)
            try:
                with sqlite3.connect(destination / name) as copy:
                    if copy.execute('PRAGMA quick_check').fetchone()[0] == 'ok':
                        break
            except sqlite3.DatabaseError:
                pass
        else:
            raise RuntimeError(f'Could not take a consistent copy of {name}')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('output', type=Path)
    parser.add_argument('--no-real', action='store_true', help='synthetic corpus only')
    parser.add_argument('--no-synthetic', action='store_true', help='real copy only')
    parser.add_argument('--chats', type=int, default=500)
    parser.add_argument('--messages', type=int, default=200)
    parser.add_argument('--repeats', type=int, default=20)
    parser.add_argument('--config', choices=['debug', 'release'], default='release')
    parser.add_argument('--worktree', action='store_true', help='measure tracked working-tree files instead of HEAD')
    args = parser.parse_args()
    output = args.output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)

    CACHE.mkdir(parents=True, exist_ok=True)
    source = CACHE / 'src'
    shutil.rmtree(source, ignore_errors=True)
    source.mkdir()
    if args.worktree:
        files = subprocess.check_output(['git', 'ls-files', '-z'], cwd=ROOT).split(b'\0')
        for name in filter(None, files):
            path = ROOT / name.decode()
            if path.is_file():
                target = source / name.decode()
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(path, target)
    else:
        archive = subprocess.run(['git', 'archive', 'HEAD'], cwd=ROOT, check=True, capture_output=True).stdout
        subprocess.run(['tar', '-x', '-C', source], input=archive, check=True)
    (source / 'Probe').mkdir()
    # Not main.swift: that name may not hold @main.
    shutil.copyfile(ROOT / 'scripts/perf/SearchProbe.swift', source / 'Probe/SearchProbe.swift')
    with open(source / 'Package.swift', 'a') as package:
        package.write(PROBE_TARGET)

    scratch = CACHE / f'scratch-{args.config}'
    sandbox_flags = ['--disable-sandbox', '-Xswiftc', '-Xfrontend', '-Xswiftc', '-disable-sandbox'] if os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX') == '1' else []
    run(['xcrun', 'swift', 'build', '--package-path', source, '--scratch-path', scratch, '--sdk', sdk_path(),
         '-c', args.config, *sandbox_flags, '-Xswiftc', '-enable-testing', '--product', 'SearchProbe'])
    binary = scratch / args.config / 'SearchProbe'

    with tempfile.TemporaryDirectory(prefix='switchboard-search-bench-') as directory:
        work = Path(directory)
        os.chmod(work, 0o700)
        env = {**os.environ, 'SEARCH_PROBE_REPORT': str(output), 'SEARCH_PROBE_CHATS': str(args.chats),
               'SEARCH_PROBE_MESSAGES': str(args.messages), 'SEARCH_PROBE_REPEATS': str(args.repeats),
               'TMPDIR': str(work)}
        paths = work / 'repo-paths.txt'
        paths.write_text(subprocess.check_output(['git', 'ls-files'], cwd=ROOT, text=True))
        env['SEARCH_PROBE_REPO_PATHS'] = str(paths)
        if args.no_synthetic:
            env['SEARCH_PROBE_SKIP_SYNTHETIC'] = '1'
        if not args.no_real:
            real = work / 'real'
            real.mkdir(mode=0o700)
            copy_databases(real)
            env['SEARCH_PROBE_REAL_DIR'] = str(real)
        run(['/usr/bin/time', '-l', binary], env=env)
    report = json.loads(output.read_text())
    report['config'] = args.config
    report['revision'] = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()
    output.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    print(output)


if __name__ == '__main__':
    main()
