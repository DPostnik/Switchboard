# Testing & Nightly Runs

## Low-Token Verification Loop

Avoid running full Swift test suites repeatedly during a task. Follow a three-stage loop:

1. **Fast lint first (<1 s, no Swift compile):** run `python3 scripts/lint-swift.py --paths FILE...` (runs `check-agent-boundary.py`, `check-app-identity.py`, and `.swiftlint.yml` warning-only checks on changed `Sources/**/*.swift` files; uses `swiftlint` when installed or a zero-dependency Python fallback otherwise).
2. **Targeted Swift tests during edits:** run `zsh scripts/test.sh --filter <TestFileOrSuite>` (single-target fast path via `swiftpm-testing-helper` when unambiguous) or `zsh scripts/test.sh --changed --paths FILE...`. Read `.build/local-build/test-last.log` on failure instead of rerunning, then rerun only failing filters.
   To find compile errors only, run `python3 scripts/swift-task.py test --build-only`: it compiles the test targets that `--target AppUITests`, `--filter` or `--changed --paths FILE...` select (default: all) and runs no Swift tests or Python checks. It uses the same flags, build lock and `.build/` cache as a test run.
3. **One final verification pass at the end:** run `--changed --paths FILE...` (or submit to `scripts/verify-project.py`). Run full `zsh scripts/test.sh` only for build/toolchain or broad cross-module changes.

## What to Test

- **Focus new tests on:** critical core logic — sandbox/permissions (`nono`, roles, access presets), data/persistence (`AppStore`, migrations, snapshots), git/worktree (`GitRunner`, worktree lifecycle), scheduler/queue (`ScheduledJobs`, delivery, verification queue) — and regression tests for recurring bugs.
- **Skip tests for trivial UI:** do not write unit tests for simple labels, spacing, or thin SwiftUI wrappers. Keep `AppUITests` focused on non-trivial view-model logic and required layout invariants (`noUnwrappedSplitOrInspectorPanes`, `noCardPushesTheChatOutOfTheWindow`).
- Extend existing pure unit tests for new branches; never delete existing tests without explicit user approval.

## Daily Scoped Runs

Run `zsh scripts/test.sh --changed --paths FILE...` (or `--base REV`, `--filter QueueTests`, `--critical`, `--quarantine`, `--include-quarantine`) to scope Swift tests.

- Output is compact; the full log is `.build/local-build/test-last.log`. Read it on failure instead of rerunning, then rerun only failing filters.
- Use `--verbose` only when passing output is needed.
- `scripts/swift-task.py` coordinates heavy slots and checkout/app-build locks via `ChatDirectoryRuntime/host_locks.py` (`~/Library/Caches/Switchboard/locks/`, driven by `host-resources.json`, with `SWITCHBOARD_LEGACY_BUILD_LOCK=1` break-glass) and passes clamped `-j` and `--disable-index-store` (`SWITCHBOARD_INDEX_STORE=1` opts in).

## Web E2E (Playwright)

`Web/e2e/` drives the real web client in Chromium on the offline preview (`/?preview=1`, sample data from `Web/src/preview/`): no Supabase, no Mac.

- Run from `Web/`: `npm run test:e2e`, or one suite with `test:e2e:overview`, `test:e2e:chat`, `test:e2e:decisions`, `test:e2e:settings`. Add `-- --project=mobile` (390x844) or `-- --project=desktop` (1440x900) for one screen size.
- Playwright starts its own Vite server on `127.0.0.1:4177`; set `PLAYWRIGHT_PORT` when the port is busy.
- First run on a machine: `npx playwright install chromium`. Both projects use Chromium only.
- After a change of `Web/package.json` or `Web/package-lock.json` (also one that you pull), run `npm ci` in `Web/` before tests or a build. `npm run build` type-checks the specs, so it fails without `@playwright/test`, and `verify-project.py` accepts only a `node_modules` that matches the lockfile.
- Import `test` from `e2e/helpers.ts`: it fails a test on any console or page error. Call `expectNoOverflowX` and `captureScreen` for each new screen; screenshots are attached to `playwright-report/`.
- A new state of the UI needs a fixture in `fixtures.ts` and, when a button changes it, a simulated result in `PreviewEngine.ts`. Vitest runs only `src/**`, never `e2e/`.
- CI runs the suites in the `Web E2E (Playwright)` job and uploads the report on failure.

## Tags & Failure Triage

Shared tags live in `Tests/TestSupport/TestTags.swift`:
- `.critical`: data/`SavedState`, delivery/queue, permissions/`nono`/revocation, launch/stop lifecycle.
- `.quarantine`: excluded by default and reported non-blockingly at night.

Triage failures by 3 signals:
1. `infra/runner`: never treat as app breakage.
2. `critical/contract`: blocks publication; fix immediately.
3. `extended/quarantine`: non-blocking nightly report.

When one test fails and the change does not explain it, rerun only that test: `zsh scripts/test.sh --filter <FailingTest>`. If it passes alone, treat it as a flake (see below) and do not rerun the suite.

Stop after 2 failed verification batches in a row for the same change. Find the cause with targeted filters and `.build/local-build/test-last.log` before a third submit, or report the blocker.

## Quarantine Policy

- 1st flake with zero `Sources/` diff -> tag `.quarantine` the same day.
- 2nd flake in 14 days or >7 days in quarantine -> rewrite deterministically or delete (with user approval).
- Outdated prose/UI test without a data/security/contract invariant -> delete or relax instead of patching strings.

## Full Suite & Nightly Checks

Run full `zsh scripts/test.sh` only for build/toolchain or broad cross-module changes.

Nightly runs execute the full Swift suite with a `.quarantine` report, 4 offline Python suites, a non-tmp `SWITCHBOARD_DATA_ROOT`, and `scripts/compat-check.py` on AC power, writing results to `~/Library/Logs/Switchboard/nightly-tests/latest-status` and `compat-status`. Protocol snapshots live in `Tests/Fixtures/compat/` and are refreshed via `scripts/compat-snapshot.py`.
