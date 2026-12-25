#!/bin/zsh
# Full Swift suite, quarantined tests (reported only) and offline Python suites against the
# committed tip of main, in a private worktree so uncommitted agent work and the main .build
# are never touched. Run daily by
# launchd (scripts/install-nightly-tests.sh); safe to run by hand.
set -uo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
BRANCH="${SWITCHBOARD_NIGHTLY_BRANCH:-main}"
identity() { python3 -B "$REPO/scripts/app_identity.py" --get "$1"; }
APP_NAME="$(identity display.name)" && APP_EXECUTABLE="$REPO/build/$(identity display.bundleName)/Contents/MacOS/$(identity display.executableName)" &&
  CACHES_NAME="$(identity stableIds.cachesDirName)" && LOGS_NAME="$(identity stableIds.logsDirName)" || exit 1
WORK="$HOME/Library/Caches/$CACHES_NAME/nightly-tests/worktree"
LOGS="$HOME/Library/Logs/$LOGS_NAME/nightly-tests"
mkdir -p "$LOGS" "${WORK:h}"
# One line per day of SSD wear counters, before the suite adds its own writes.
zsh "$REPO/scripts/perf/ssd-wear-log.sh"
# On battery macOS keeps the sleeping Mac only in short DarkWake windows: on 2026-11-15
# the build took 2.8 hours and tests with timeouts failed across sleep. Skip such nights
# instead of reporting false failures; keep the previous result in the status line.
if ! pmset -g batt 2>/dev/null | head -1 | grep -q "'AC Power'"; then
  previous=$(head -1 "$LOGS/latest-status" 2>/dev/null)
  [[ $previous == skipped:* ]] && previous=${${(M)previous:#*\| last run: *}#*\| last run: }
  echo "skipped: battery $(date +%Y-%m-%dT%H:%M:%S)${previous:+ | last run: $previous}" >"$LOGS/latest-status"
  exit 0
fi
stamp=$(date +%Y-%m-%d_%H%M)
log="$LOGS/$stamp.log"

{
  if [[ ! -d "$WORK/.git" && ! -f "$WORK/.git" ]]; then
    git -C "$REPO" worktree prune
    git -C "$REPO" worktree add --detach "$WORK" "$BRANCH"
  fi
  git -C "$WORK" checkout --detach --force "$BRANCH" && git -C "$WORK" clean -fdq -e .build
} >"$log" 2>&1
commit=$(git -C "$WORK" rev-parse --short HEAD 2>/dev/null || echo unknown)
echo "Nightly full suite: $BRANCH @ $commit, $(date)" >>"$log"

start=$SECONDS
failures=()
# Runs one suite in $WORK; a failure is recorded and later suites still run.
# caffeinate holds the Mac awake (system sleep is preventable on AC power only) for the suite.
suite() {
  local name=$1; shift
  { echo; echo "Suite: $name"; } >>"$log"
  (cd "$WORK" && caffeinate -i -s "$@") >>"$log" 2>&1 || failures+=("$name")
}
# The real nono boundary test skips itself without the helper or with a state folder under the temporary folder.
suite "nono helper" python3 -B "$WORK/scripts/prepare-nono.py" "$WORK/.build/nono"
data_root="${WORK:h}/data-root"
rm -rf "$data_root" && mkdir -m 700 "$data_root"
suite "Swift" env SWITCHBOARD_DATA_ROOT="$data_root" zsh scripts/test.sh --verbose
summary=$(grep -m1 ' Test run with ' "$log" || grep -E '^FAILED|error:' "$log" | tail -1)
flaky=$(grep -m1 '^FLAKY' "$log" | sed 's/\. Not a regression.*//')
[[ -n $flaky ]] && summary="$summary | $flaky"
# Quarantined tests are reported but never change the result.
{ echo; echo "Suite: quarantine (non-blocking)"; } >>"$log"
if ! (cd "$WORK" && SWITCHBOARD_DATA_ROOT="$data_root" caffeinate -i -s zsh scripts/test.sh --quarantine --verbose) >>"$log" 2>&1; then
  summary="$summary | quarantine: failed (non-blocking)"
elif ! grep -q '^No tests tagged .quarantine' "$log"; then
  summary="$summary | quarantine: passed"
fi
rm -rf "$data_root"
suite "BrowserRuntime" python3 -B -m unittest discover -s Tests/BrowserRuntime -p 'test_*.py'
suite "UserChromeRuntime" python3 -B -m unittest discover -s UserChromeRuntime -p 'test_transport.py'
suite "SandboxRuntime" python3 -B SandboxRuntime/test_mcp_host.py
suite "app version" python3 -B scripts/test-app-version.py
# Needs Python 3.11+; launchd's PATH finds the system Python 3.9 first.
suite "verification" env PATH="/opt/homebrew/bin:$PATH" python3 -B scripts/test-verification.py
if (( $#failures )); then
  result=failed summary="failed suites: ${(j:, :)failures} | $summary"
elif [[ -n $flaky ]]; then result=flaky; else result=passed; fi
echo "$result $commit $(date +%Y-%m-%dT%H:%M:%S) $((SECONDS - start))s ${summary}" >"$LOGS/latest-status"
ln -sf "$log" "$LOGS/latest.log"
# Keep two weeks of logs.
ls -1t "$LOGS"/*.log(N) | tail -n +15 | xargs rm -f 2>/dev/null

if [[ $result != passed ]]; then
  # Posted by the app so a click opens latest.log; osascript (opens Script Editor) is the fallback.
  [[ -x $APP_EXECUTABLE ]] && "$APP_EXECUTABLE" --nightly-tests-report "$result" "$commit: $summary" >/dev/null 2>&1 ||
  osascript -e "display notification \"$commit: ${summary//\"/}\" with title \"$APP_NAME: nightly tests $result\"" >/dev/null 2>&1
fi
# Upstream agent CLI check (seconds; skipped on battery). Live no-inference tests only for a newly installed,
# unverified version and only when the suite built and passed. Writes compat-status next to latest-status.
live=(); [[ $result != passed ]] && live=(--no-live)
{ echo; echo "Compatibility check, $(date)"; } >>"$log"
[[ -f "$WORK/scripts/compat-check.py" ]] && python3 -I "$WORK/scripts/compat-check.py" --worktree "$WORK" --app "$APP_EXECUTABLE" $live >>"$log" 2>&1
(( $#failures == 0 ))
