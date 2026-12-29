#!/usr/bin/env python3
"""Run the offline Python contract checks of scripts/test.sh at the same time; print only what fails."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shlex
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
CHECKS = tuple(f'scripts/test-{name}.py' for name in (
    'app-identity', 'changelog', 'app-version', 'lint-swift', 'schedule-control', 'job-browser-import', 'compat-check',
    'access-review', 'project-diagnostics', 'host-resources', 'cross-review', 'swift-task', 'chat-directory-state',
    'account-limits', 'chat-directory-permissions', 'backlog', 'chat-control', 'mail-runtime', 'prepare-nono', 'watchdog'))
WORKERS = min(8, max(2, (os.cpu_count() or 4) // 2))


def run_checks(commands, workers=WORKERS):
    """Run each command (a script and its arguments). Returns 1 after it printed the output of every failed one."""
    def run(command):
        return subprocess.run([sys.executable, '-B', *command], cwd=ROOT, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
    failed = 0
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for command, result in zip(commands, pool.map(run, commands)):
            if result.returncode:
                failed = 1
                print(f'{result.stdout}\n{command[0]} failed; rerun: python3 -B {shlex.join(command)}', file=sys.stderr, flush=True)
    return failed


if __name__ == '__main__':
    raise SystemExit(run_checks([(check,) for check in CHECKS]))
