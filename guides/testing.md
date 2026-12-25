# Testing & Nightly Runs

## Daily Scoped Runs

Run `zsh scripts/test.sh --changed --paths FILE...` (or `--base REV`, `--filter QueueTests`, `--critical`, `--quarantine`, `--include-quarantine`) to scope Swift tests.

- Output is compact; the full log is `.build/local-build/test-last.log`. Read it on failure instead of rerunning, then rerun only failing filters.
- Use `--verbose` only when passing output is needed.
- Extend existing pure unit tests for new branches; never delete existing tests without explicit user approval.
- `scripts/swift-task.py` holds `~/Library/Caches/Switchboard/build.lock` and passes `--disable-index-store` (`SWITCHBOARD_INDEX_STORE=1` opts in).

## Tags & Failure Triage

Shared tags live in `Tests/TestSupport/TestTags.swift`:
- `.critical`: data/`SavedState`, delivery/queue, permissions/`nono`/revocation, launch/stop lifecycle.
- `.quarantine`: excluded by default and reported non-blockingly at night.

Triage failures by 3 signals:
1. `infra/runner`: never treat as app breakage.
2. `critical/contract`: blocks publication; fix immediately.
3. `extended/quarantine`: non-blocking nightly report.

## Quarantine Policy

- 1st flake with zero `Sources/` diff -> tag `.quarantine` the same day.
- 2nd flake in 14 days or >7 days in quarantine -> rewrite deterministically or delete (with user approval).
- Outdated prose/UI test without a data/security/contract invariant -> delete or relax instead of patching strings.

## Full Suite & Nightly Checks

Run full `zsh scripts/test.sh` only for build/toolchain or broad cross-module changes.

Nightly runs execute the full Swift suite with a `.quarantine` report, 4 offline Python suites, a non-tmp `SWITCHBOARD_DATA_ROOT`, and `scripts/compat-check.py` on AC power, writing results to `~/Library/Logs/Switchboard/nightly-tests/latest-status` and `compat-status`. Protocol snapshots live in `Tests/Fixtures/compat/` and are refreshed via `scripts/compat-snapshot.py`.
