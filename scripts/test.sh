#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check-agent-boundary.py
for check in scripts/test-changelog.py scripts/test-schedule-control.py scripts/test-job-browser-import.py scripts/test-compat-check.py scripts/test-access-review.py scripts/test-project-diagnostics.py scripts/test-cross-review.py scripts/test-swift-task.py scripts/test-chat-directory-state.py scripts/test-mail-runtime.py scripts/test-prepare-nono.py; do
  if ! output="$(python3 -B "$check" 2>&1)"; then
    print -u2 -- "$output"
    print -u2 "$check failed; rerun: python3 $check"
    exit 1
  fi
done
python3 scripts/swift-task.py test "$@"
