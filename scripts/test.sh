#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check-agent-boundary.py
python3 -B scripts/check-app-identity.py
python3 -B scripts/check-feature-map.py
# verify-project.py sets this when no path of the batch is an input of these checks.
if [[ "${SWITCHBOARD_SKIP_PYTHON_CHECKS:-}" != 1 ]]; then
  python3 -B scripts/run-python-checks.py
fi
# Swift Testing starts up to two tests per core. Tests that block a thread (processes, git, main-actor UI) then starve
# the rest, and tests with real deadlines fail at random. Half the cores leaves free threads: on 8 cores the default
# failed 7 tests of 1,409, widths 4 and 6 failed none in 5 runs (2026-12-24).
cores=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$(( cores > 4 ? cores / 2 : 2 ))
python3 scripts/swift-task.py test "$@"
