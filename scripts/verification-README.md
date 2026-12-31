# Explicit batch verification pilot

`python3 scripts/verify-project.py` operates a durable local queue in `.build/verification`.
It never claims the shared dirty working tree as one task's changes. Submit an explicit
Git patch and base commit. The patch must include each relevant added file. Never put
credentials or private app state in a patch.

A task manifest is a JSON object:

```json
{
  "id": "queue-check-1",
  "title": "Verify queue change",
  "base": "HEAD",
  "patch": "/absolute/path/task.patch",
  "checks": [{"kind": "native-tests", "filters": ["QueueTests"]}],
  "needs_live": true,
  "restrictions": {},
  "dependencies": []
}
```

Run commands from the repository:

```sh
python3 scripts/verify-project.py submit /absolute/path/task.json
python3 scripts/verify-project.py status
python3 scripts/verify-project.py plan
python3 scripts/verify-project.py run --drain
python3 scripts/verify-project.py cancel queue-check-1
python3 scripts/verify-project.py recover
```

`plan` persists a compatible batch. `run` executes one planned or newly planned batch.
Task IDs bind immutable inputs. Use a new ID after changing a patch. Submission copies
and validates the explicit patch and resolves the base to a commit. Compatible tasks
can share a combined snapshot and one build. Conflicting patches fail before commands
run. The queue's executor lock serializes the persistent checkout. A waiting guard holds
the lease until the check command finishes, including after coordinator exit. The
command and its persistent helpers do not inherit the lease. If the guard itself
is forcibly killed, this protection no longer applies. Native scripts
coordinate heavy slots, checkout locks and `app-build.lock` through `ChatDirectoryRuntime/host_locks.py`
and `~/Library/Caches/Switchboard/host-resources.json` (with a shared-lock bridge on legacy `build.lock`
and `SWITCHBOARD_LEGACY_BUILD_LOCK=1` break-glass). Before every check the CLI probes the slot pool
(`LOCK_SH|LOCK_NB`), external heavy jobs, memory pressure and free disk against the hardware-tiered
`maxHeavyJobs` and `minFreeDiskGB` limits, deferring when capacity is full, disk is low, memory pressure
is elevated, a legacy exclusive `build.lock` is held (`legacy_build_running`), or a check exits `75`. The 1-minute load
is printed for information and never defers a check: it stays high for a minute after the last job ends.
A busy host leaves admission planned without consuming an attempt; it does not launch
a background retry. External heavy jobs are counted with `ps` (excluding active `SWITCHBOARD_BUILD_TOKEN`
slot holders). Under Switchboard's external boundary `ps` cannot run, so the counts come from the running
app: `weightedHeavySlotsUsed`, `externalHeavyJobCount`, `heavyJobCount` and `memoryPressure` in
`host-directives.json`, sampled about every 30 seconds. A sample older than 120 seconds, or older than the
end of the batch's previous check, is not used. Without a count the check starts and the diagnostic text
says so; the shared slot pool still coordinates builds. The count is a courtesy, not a security control: builds and
tests always run inside the chat's boundary. Capacity loss after completed checks blocks the batch rather than
replaying its build. A later explicit run can admit still-planned work.

Supported checks are `build`, `native-tests`, `web-build`, `web-tests`, and `verification-tests`. Native tests
require explicit test filters and imply a preceding build. The full native suite (`--full-native-tests`, or a
manifest with `native-tests` and empty `filters`) is refused at submission unless the task changes a
build/toolchain input (`BUILD_TOOLCHAIN_PATHS` in `scripts/verify-project.py`; `scope_reason` is then filled in when
omitted) or passes `--allow-full-native-tests --scope-reason "..."` (manifest: `"allow_full_native_tests": true` and a
nonblank `scope_reason`). The task, the batch and the check's JSON sidecar record both values. Web tests require explicit
`src/...test.ts(x)` or `src/...spec.ts(x)` paths. Shell commands in task data are not
supported. No dependency installer runs automatically; see "Web dependencies" below. Restrictions support boolean `allow_tests` and `allow_publish`; prohibited operations
are blocked, and unknown policies are rejected. Dependencies name submitted task IDs.
The CLI preserves their ordered ancestor patches when constructing dependent snapshots.

Each check has a unique `.build/verification/logs/` output log and JSON sidecar with
snapshot identity, exact command, input file hashes, tool versions and executable
paths, elapsed time and exit status. Native test output is copied from `test-last.log`
to a unique companion log. `status.json` is an atomic, versioned UI projection; the
SQLite queue is authoritative. Interrupted execution becomes `interrupted`, not a
passing result. `recover` does not repeat commands. Do not retry uncertain external
actions after a transport failure.

Each successful native build archives its signed bundle under the batch directory,
with its verified tree, executable SHA-256, and digest of all bundle resources and modes. Later batches cannot overwrite that
archive. Exact machine-check cache reuse includes tree, toolchain, scripts and check
scope. A flaky native result is flagged and does not become a cached pass.

## Two-failure cap

The queue counts consecutive `failed` batches per chat session (`manual` without one) and base commit. After 2
failures the next submission on that base is refused: find the cause with targeted local checks first. A pass
(`verified` or `awaiting_live`) resets the count, and another base commit has its own count. Conflicts, interruptions
and capacity deferrals do not count. To submit anyway, pass `--override-failure-cap --scope-reason "what changed"`
(manifest: `"override_failure_cap": true` and a nonblank `scope_reason`). Resubmitting an existing task ID is not a
new submission.

## Web dependencies

`web-build` and `web-tests` use a copy of an existing `Web/node_modules`; the queue never runs `npm`. The source is
the first real (not symlinked) directory whose `.package-lock.json` matches the submitted `Web/package-lock.json`:
the `--worktree` checkout first, then the repository. Every installed package must have the same version, integrity
and URL, and only optional packages for another `os`/`cpu` may be missing. `submit-files` checks this at once, and the
batch checks it again before its first check, so a mismatch never costs a Swift build.

On a mismatch run the printed `cd <checkout>/Web && npm ci`, then resubmit. If the sandbox has no network access,
request it through the normal approval or ask the user to run the command. Never drop or bypass the web checks.

The copy is an APFS clone (a plain copy across volumes) staged in `.build/verification/staging`. It replaces the
checkout's `Web/node_modules` only after it validates and the source is unchanged, so a concurrent `npm ci` or a crash
cannot leave a partial install in use. `web-node-modules-stamp.json` skips the copy while the source is the same.
`.vite` and `.cache` are removed from the copy and again before each web check.

## Worktree chats and `docs/improvements.md`

A chat in a separate git worktree (`.git` is a file, outside the main checkout) skips this log: never read or write the main repository's gitignored `docs/improvements.md` (it is outside the worktree boundary); put the summary in the final reply and `CHANGELOG.md`.

## App code: install, restart and live check

App code is every input of `scripts/build-app.sh`; `is_app_code` in `scripts/verify-project.py`
defines it, and `RunningBuild.isAppCode` in the app repeats the list (a Swift test compares them). Every app code change ends with the new build installed and one restart request. The
live check is a separate question:

- `submit-files` with app code defaults to `needs_live: true` and adds a `build` check when none is given.
- `--needs-live` requests a live check for files outside app code.
- `--no-live` opts out of the live check. Use it only when the running app cannot show the change (for
  example a refactoring that tests cover) or when the user asked to skip the check. Then run `install`
  and request the restart anyway, before `publish`. The only exception is identical app code, below.
- A manifest passed to `submit` states `needs_live` itself; there is no default.

After publishing app code, `publish` and `reconcile` add `installed_app` to the result. `state` is
`installed`, `restart_pending` (the bundle waits in `build/.pending`) or `stale`. `stale` means that the
installed and running app do not contain the change; `next` and `note` name the exact next step. That step
is `install BATCH_ID`, or `zsh scripts/build-app.sh` from `main` when the batch cannot be installed any more.

**Identical app code: no second install or restart.** A verified and live-checked batch can fail to publish
because the remote base moved. If the new base changes no app code, the batch that verifies the same change
again builds the same app. Submit it with `--no-live` and a scope reason, then `publish` without `install`.
`publish` compares the app code of the installed build with the published commit:

- `installed`: the installed build has the same app code. Check with `project_diagnostics` `app` that this
  build is the running one, and finish. Its commit differs from the published commit; that is expected.
- `restart_pending` or `stale`: the normal rule applies.

`install` accepts a `published` batch only while its commit is the tip of `main`, both locally and on
the remote. Otherwise its bundle is older than `main` and the install is refused.

A task with `needs_live` remains `awaiting_live`. The explicit lifecycle is:

```sh
python3 scripts/verify-project.py install BATCH_ID
python3 scripts/verify-project.py confirm-live BATCH_ID /absolute/path/evidence.json
python3 scripts/verify-project.py publish BATCH_ID /absolute/path/messages.json --expected-remote-base FULL_COMMIT
python3 scripts/verify-project.py reconcile BATCH_ID
```

`install` validates the archived signature and executable identity, takes a bounded lock on
`~/Library/Caches/Switchboard/locks/app-install.lock` without nesting a build, stages the bundle, and preserves the replaced
bundle in `build/.replaced` for the old running process. It writes durable install and
restart intent before acting. It requests a restart exactly once, then returns
`waiting_for_restart`. Under the external boundary (`SWITCHBOARD_EXTERNAL_SANDBOX=1`) it does not run
`scripts/request-app-restart.sh`: it finishes the install, records the attempt and prints that the agent
must stop its leftover background tasks and sub-agents (they hold the restart), call the app-owned
`request_app_restart` tool exactly once, then end the turn and wait. An existing attempt blocks repetition, including after uncertain
transport delivery. Installation does not mark live behavior verified.

Only one batch at a time owns the installed bundle. `install` records an install lease in the
queue database (holder batch and install time) before it replaces `build/Switchboard.app`. While
the holder still waits for live verification, `install` of a different batch is refused
before anything is checked, staged or replaced: it exits 1 with a one-line reason on stderr (holder
batch, its task IDs and titles, how long ago it was installed, what it waits for) and the same details
as JSON on stdout. It consumes no install or restart attempt. The holder keeps the lease while any of its
tasks is `awaiting_live`. Successful `confirm-live` releases the hold immediately, before
publication. `verified` tasks never hold the installed bundle, regardless of publication policy.
Publication uses the archived snapshot and saved live evidence, so another batch may install
while the verified batch prepares its commits and push. A failed live check is recorded with
`python3 scripts/verify-project.py fail-live BATCH_ID --reason "Observed failure"`; it marks pending
live tasks `blocked`, releases their hold, and prevents publication. Invalid or incomplete evidence
keeps tasks awaiting live verification; a restart or an idle chat is not verification. Other final
states (`published`, `failed`, `cancelled`, `interrupted`, `conflict`) do not hold either. A lease
older than 15 minutes (`INSTALL_LEASE_LIMIT_SECONDS`) no longer blocks. While its batch waits for the restart, also with the app down, the
time stands still; it starts again when the app reports `lastRestartAt`. After 45 minutes (`RESTART_WAIT_HARD_CAP_SECONDS`) without that the batch
ends as `stale_restart_wait` and frees the lease and the slot, so an abandoned chat cannot block
everyone; the next install says it took over the stale lease. `install BATCH_ID --take-over` installs
anyway and records the displaced batch in the lease and in `install-attempt.json`; it is never automatic
and needs the user's approval, because the displaced chat's `confirm-live` can no longer match.
Re-running `install` for the holder batch still stops at its existing attempt. `status` adds
`install_lease` (holder, tasks, `age_seconds`, `holds`, `expired`, `expires_in_seconds`, `displaced`),
plus `slot_generation`, `release_slot`, and `waitlist` (also projected into `status.json` as optional
`schemaVersion: 1` fields).

## The app's check of the running build

Each task in `status.json` carries `requester` (the chat session that submitted it) and, after publication, `commit`.
The running app compares its own build with `main` (app code only). When `main` has app code that the build lacks, the
Mac sidebar shows it. The app also wakes the chat that moved `main`, once per `main` tip, unless that chat installed a
build, requested a restart, still works or has a batch in the queue. The chat comes from `requester` and `commit`; for a
commit pushed without the queue it must be the only chat of the project that was working at that moment. The app never
builds, installs or restarts because of this check.

## Release slot and FIFO waitlist

To prevent parallel chats from rebuilding against a stale `HEAD` while another chat awaits app
restart and publication, `needs_live: true` cycles are serialized through a single `release_slot`:

```sh
python3 scripts/verify-project.py wait --title "Short task title" [--worktree PATH] [--fetch]
python3 scripts/verify-project.py submit-files --title "Short title" --files path/a path/b [--worktree PATH] [--build] [--native-tests Filter | --full-native-tests [--allow-full-native-tests]] [--web-build] [--web-tests src/x.test.ts] [--verification-tests] [--scope-reason "..."] [--override-failure-cap] [--needs-live | --no-live] [--run]
python3 scripts/verify-project.py status [--full | --batch ID | --task ID]
python3 scripts/verify-project.py release-slot [BATCH_ID] [--force] [--reason "..."]
python3 scripts/verify-project.py dequeue [ENTRY_ID]
```

- If the slot is free (or reserved for the calling chat), `wait` claims it in stage `preparing` and returns `state: "acquired"` with `head`, `origin_main_sha`, `head_matches_origin_main`, and `behind_origin_main`. With `--fetch`, it runs a non-fatal `git fetch origin main` (15 s timeout) after acquiring the slot.
- If another chat holds the slot and Switchboard App's `VerificationQueueObserver` is active (`host-directives.json` reports a live `appPid` and `supportsQueueWake: true`), `wait` enqueues the caller in `waitlist` and returns `state: "queued"`; the chat ends its turn immediately with no `schedule` polling timers.
- Without a live observer, `wait` and `run` exit `2` (`deferred_no_observer`) instead of stranding the chat.
- Build/test failures keep the slot in `fixing` (10 min, extended up to 30 min while the holder chat is busy). When the same holder retries a failed/cancelled/interrupted/conflict/blocked batch in `preparing`/`building`/`fixing`/`awaiting_install`, the slot rebinds atomically inside `BEGIN IMMEDIATE` without displacing the holder or bumping `slot_generation`. `awaiting_restart` shares `INSTALL_LEASE_LIMIT_SECONDS` (15 min, paused while `restartPending: true`).
- `status` defaults to a compact view (`compactVersion: 1`, `<= 6 000` UTF-8 bytes) that pins the calling chat's and active slot's tasks/batches; `.build/verification/status.json` stays full (`schemaVersion: 1`). Use `status --batch ID`, `status --task ID`, or `status --full` for full inspection.
- `submit-files` builds an explicit patch relative to `--base` (default `HEAD`, resolved to a full SHA) without mutating `.git/index` (`GIT_OPTIONAL_LOCKS=0`), reports `omitted_dirty_files`, rejects secrets (`.env*` except templates), `docs/`, `.build/`, `build/`, symlinks, globs, and gitignored files, deduplicates matching non-terminal tasks, and automatically creates `-r2` retries after terminal failures/interruptions.
- On `publish`, `fail-live`, `cancel`, or `release-slot`, the slot atomically transitions to `reserved` for the head of `waitlist` and Switchboard App wakes that chat with a fixed app-owned continuation message.
- Only the Switchboard app uses `claim-autonomous-restart BATCH_ID [--ttl 900]` and `renew-slot BATCH_ID [--ttl 900]`. A staged autonomous build frees the slot with `release-slot BATCH_ID` while it waits for an idle moment, so manual batches never wait for it; the batch stays `awaiting_live`. The app claims the slot in stage `awaiting_restart` right before the restart, renews it during the observation and before the push, and frees it at every end. A claim refuses a slot that another chat holds and an installed batch that still waits for its live check (exit `3`); a renewal works only for the batch that holds the slot.
- `needs_live: false` tasks do not claim `release_slot` and run whenever `executor.lock` is free, except while `restartPending: true` (when they queue as `non_live` and wake after restart).

## Commit stacks

To integrate several finished tasks, cherry-pick or rebase each one as its own commit in a separate worktree, then submit the range.
Never flatten several tasks into one commit.

```sh
python3 scripts/verify-project.py submit-commits --range origin/main..HEAD --worktree PATH [--title "Stack name"] [--allow-dirty] [check, policy and live flags of submit-files] [--run]
python3 scripts/verify-project.py publish BATCH_ID --expected-remote-base FULL_COMMIT
```

- Each commit becomes one task that depends on the task before it. All tasks share the base, the checks and `needs_live`, so one batch verifies the stack with one build. `publish` then creates one commit per task with the stored messages.
- App code in any commit adds a build and defaults the stack to `needs_live`. A build/toolchain input in any commit permits `--full-native-tests`.
- The range must be linear, with its base an ancestor of its tip. The command refuses merge and empty commits, a missing message, `Co-Authored-By:`, `docs/`, build folders, secret env files, symlinks, submodules, newly added gitignored files and invalid `changelog.d/` fragments. It also refuses uncommitted changes to tracked files without `--allow-dirty`; they never enter the stack.
- A stack never rides a train. A repeated command finds its queued tasks; after a failure it creates `-r2` tasks. If a commit cannot be submitted, the command cancels the tasks it added before it.
- Warm worktree pool slots (`slot-<digits>` linked worktrees) run with `--pool-no-restart` (no `request_app_restart`), so `submit-files`, `submit-commits`, and `install` refuse them unless `--solo` is passed and steer to Channel 3 `park_branch`.
- Keep local `main` at the base. Published commits have new IDs, so a stack committed directly on local `main` blocks the local synchronization after `publish`.

## Bors-style train batching and culprit finding (SQLite schema v3)

The queue database uses `PRAGMA user_version = 3` with an additive migration from v2 and a fail-fast version gate: an older script refuses to open a v3 database rather than mutating it.

```sh
python3 scripts/verify-project.py submit-files --title "Short title" --files path/a --commit-message "Fix thing" [--solo] --build --native-tests Filter
python3 scripts/verify-project.py train-run [--train-id ID] [--no-debounce] [--reclaim-reason REASON]
python3 scripts/verify-project.py train-status [TRAIN_ID]
python3 scripts/verify-project.py reclaim-train-leader TRAIN_ID --reason "..."
python3 scripts/verify-project.py mark-train-state TRAIN_ID --state STATE [--detail "..."]
```

- **Default opt-in & HEAD compatibility:** `submit-files` marks `needs_live` tasks `train_eligible` by default when `--commit-message` is provided (pass `--solo` to opt out) and records `touched_targets` from file paths. Before boarding, each patch is checked against current `HEAD` with a cached `git apply --check` (never mutating the working tree). Patches that fail `HEAD` become `conflict` (0 failure cap, single wake); inter-task conflicts increment `skip_count` (`skip_count >= 3` or eligible wait `> 3600 s` outside active trains becomes `stale` with a single wake).
- **Persisted debounce & multi-owner slot:** When fewer than `maxBatchSize` (default `4` on Tier H) compatible tasks are queued and more than one chat is busy, `train-run` persists a `CollectingTrain` deadline (`trainDebounceSeconds`, default `15 s`) in `train_runs` and acquires a multi-owner `release_slot` (`slot_kind = 'train'`, `participant_requesters`, `train_leader`). `VerificationQueueObserver` watches persisted `train_runs` and wakes the leader or a participant if the CLI dies mid-collection or mid-isolation, using idempotent `deliveredWakes["train:<trainID>:<taskID>:<outcome>"]` keys.
- **Culprit finding without partial publishing:**
  - Infra failures (`exit 75`, `ENOSPC`, OOM `137`/`-9`/`Killed: 9`, `syspolicyd` hold, and 1st `exit 124`) pause the train (`infra_requeue`, 0 failure cap; the 2nd counted infra failure escalates). A 2nd `exit 124` is treated as a code failure and isolated.
  - Multi-task test failures run one serial flake retry (`flake_check`) before isolating.
  - Cached `base_health[HEAD] == 'base_broken'` short-circuits immediately (0 cap, auto-requeues when `HEAD` changes). If `>= 2` singletons fail during isolation, bare `HEAD` is verified; a failing bare `HEAD` records `base_broken(head_sha)` with 0 cap.
  - Fast-path suspect eviction checks `S \ {s}` when a failing log target uniquely maps to one task `s`, then verifies `{s}` alone (`failed` +1 cap, or `batch_conflict` 0 cap auto-requeued after the train finishes without premature wake). Otherwise parallel 2-slot Bors binary split runs in ephemeral `.build/verification/bisect-worktrees/` (cleaned immediately with their snapshots and refs) within `2 * N + 2` probes and `1800 s`.
  - **Mandatory final combined verification:** Split halves are never published directly. Survivors `S \ C` are recombined on current `HEAD`, verified together (archiving the bundle and recording `verified_head_sha`), installed once, restarted once, confirmed by participants (`confirm-live`, or leader `--all-participants` after TTL), and published once using stored per-task commit messages.
  - **Head drift & `PublishConflict`:** `publish` refuses if `HEAD` drifted from `verified_head_sha` (moving the train to `recombining`). On non-fast-forward push rejection, `publish` runs `reconcile_publication`: a confirmed remote tip transitions to `published`, a moved remote transitions to `recombining` (0 cap), and an uncertain transport failure transitions to `escalated` (`reconcile BATCH_ID` remains runnable after slot release).

After restart, `confirm-live` accepts either an explicit JSON evidence file (`confirm-live BATCH_ID evidence.json`) or CLI flags (`confirm-live BATCH_ID --check "Observed check" [--verified-by ...] [--pid INT]`). In CLI flag mode, it auto-assembles `live-evidence.json` (`evidence_source: "cli_auto_assembled"`) via `libproc`, requires at least one non-empty `--check`, `restart_pending == false`, an active matching `install_lease`, exact archived bundle/executable digest and `codesign --verify --deep --strict` parity, and `process_started_at >= install_lease.installed_at` (rejecting confirmation before restart). Evidence is saved under the batch directory.

`publish` uses the commit messages stored at submission (`--commit-message`, `submit-commits`), or accepts either `messages.json` or `--message "Commit message"` (for single-task batches), with a mandatory `--expected-remote-base FULL_COMMIT`. It requires verified tasks, allowed publication policy and recorded live evidence when requested. It creates per-task commits with the exact final verified tree, then pushes with an exact remote-base lease. After confirmation, it fast-forwards the checked-out target branch. Never chain `git reset --hard` after `publish`: it triggers `askList` and risks wiping parallel chats' uncommitted edits.
Edits already present in the published commit stop appearing in `git status`, and
unrelated staged, unstaged, and untracked work stays in place. The result reports
`local_sync.state` separately from remote publication. A different checked-out branch,
divergent history, or conflicting local edits can block synchronization.
An exclusive durable publication attempt prevents blind push retries. `reconcile` reads
the remote tip and can finish local synchronization for that exact published commit
without repeating the push. When `local_sync` is blocked by an orphaned dirty file (for example an uncommitted `CHANGELOG.md` edit from another chat), the result lists `behind_commits`, `conflicting_files`, `already_published_files`, and `stale_changelog_fragments`; run `python3 scripts/verify-project.py sync-local [--dry-run] [--prune-stale-fragments]` to inspect blockers and safely fast-forward local `main` once the conflicting file(s) are resolved without touching unrelated edits. Existing permissions and project restart rules still apply.

### Emergency slot recovery and DB backup rollback

- If a `run` process died mid-batch (`status == 'running'`), run `python3 scripts/verify-project.py recover` to mark it `interrupted`, then resubmit (or let `submit-files` create `-r2`).
- If a slot is wedged by a dead or abandoned holder, release it explicitly with `python3 scripts/verify-project.py release-slot --force --reason "..."`.
- Before rolling out queue changes, back up `.build/verification/queue.sqlite3` and `.build/verification/status.json` into `.build/verification/backups/pre-<tag>-<ts>/`. To roll back in an idle window (no active `run`), restore both files from the backup directory and run `python3 scripts/verify-project.py status` to verify.

Cheap policy checks: `python3 scripts/test-verify-project.py`. Snapshot and queue tests
are separate Python checks. These checks do not build or launch the app.

## Bootstrap of the coordinator

The first coordinator change is validated with the existing repository build workflow,
then affected/full checks as required, and one app restart. This bootstrap uses the
current authorized source tree so that an older HEAD-only patch snapshot cannot replace
other pending live app changes. The queue itself is exercised with lightweight fixture
repositories before it owns a real app verification. This exception is limited to the
coordinator's bootstrap; later queue tasks still require explicit patch ownership.

For coordinator Python changes, request `verification-tests` in the task manifest:

```json
{"kind": "verification-tests", "filters": []}
```

This fixed check runs `python3 -B scripts/test-verification.py`, which invokes only the
four lightweight queue, snapshot, CLI policy and integration suites, all at the same time
(the integration suite in four `--shard INDEX/TOTAL` parts). It accepts no
arbitrary test paths and does not recurse into itself. Native checks remain separate.
The `allow_tests: false` restriction also blocks this check.

## Check lanes

A batch or train runs its checks in up to three lanes at the same time: `build` then `native-tests`,
`web-build` then `web-tests`, and `verification-tests`. After a failure no further check starts, but
the running ones end. A lane that finds no room on the host runs again after the other lanes, one
check at a time; only then does the batch become `planned` or `blocked`.

`native-tests` skips the Python contract checks (`scripts/run-python-checks.py`) when no path of the
batch is an input of them (`affects_python_checks` in `verify-project.py`). A direct
`scripts/test.sh` always runs them.

## Delivery scope

The Python CLI and its tests work independently of the optional native status view.
This CLI delivery does not install or publish pending native UI changes. Queue
state and build artifacts remain local and must not be committed.
