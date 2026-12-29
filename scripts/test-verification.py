#!/usr/bin/env python3
"""Run the fixed lightweight verification workflow suites; never build the app."""
from pathlib import Path
import runpy

INTEGRATION_SHARDS = 4
SUITES = (
    ('scripts/test-verification-queue.py',),
    ('scripts/test-verification-snapshot.py',),
    ('scripts/test-verify-project.py',),
    *(('scripts/test-verification-integration.py', '--shard', f'{index}/{INTEGRATION_SHARDS}') for index in range(INTEGRATION_SHARDS)),
)


def main():
    run_checks = runpy.run_path(str(Path(__file__).with_name('run-python-checks.py')))['run_checks']
    # The suites mostly wait for git, so all of them run at the same time.
    return run_checks(SUITES, workers=len(SUITES))


if __name__ == '__main__':
    raise SystemExit(main())
