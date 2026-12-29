#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check-agent-boundary.py
python3 -B scripts/check-app-identity.py
python3 -B scripts/check-feature-map.py
for check in scripts/test-app-identity.py scripts/test-changelog.py scripts/test-app-version.py scripts/test-lint-swift.py scripts/test-schedule-control.py scripts/test-job-browser-import.py scripts/test-compat-check.py scripts/test-access-review.py scripts/test-project-diagnostics.py scripts/test-host-resources.py scripts/test-cross-review.py scripts/test-swift-task.py scripts/test-chat-directory-state.py scripts/test-account-limits.py scripts/test-chat-directory-permissions.py scripts/test-backlog.py scripts/test-chat-control.py scripts/test-mail-runtime.py scripts/test-prepare-nono.py scripts/test-watchdog.py; do
  if ! output="$(python3 -B "$check" 2>&1)"; then
    print -u2 -- "$output"
    print -u2 "$check failed; rerun: python3 $check"
    exit 1
  fi
done
# Swift Testing starts up to two tests per core. Tests that block a thread (processes, git, main-actor UI) then starve
# the rest, and tests with real deadlines fail at random. Half the cores leaves free threads: on 8 cores the default
# failed 7 tests of 1,409, widths 4 and 6 failed none in 5 runs (2026-12-24).
cores=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$(( cores > 4 ? cores / 2 : 2 ))
python3 scripts/swift-task.py test "$@"
