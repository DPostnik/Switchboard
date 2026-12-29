# Remote CI

Workflow: `.github/workflows/ci.yml` (`cancel-in-progress: true` on all branches).

- **`Web tests & build`** (`ubuntu-latest`: Web, Chrome extension, Supabase Postgres) runs on every `push` and `pull_request`.
- **`Web E2E (Playwright)`** (`ubuntu-latest`: offline `/?preview=1` Chromium tests across 390x844 and 1440x900 with `~/.cache/ms-playwright` caching) runs on every `push` and `pull_request`.
- **`macOS headless tests & app build`** (`xcode-27` / Swift 6.4) runs only on `workflow_dispatch` and `pull_request`. `main` pushes rely on the local verification queue and nightly run.
- CI skips GUI and live checks; final `main` publication still requires local build, signing, and live verification.

## Intermediate Remote Checks

- Push `ci/<topic>` or `wip/<topic>` from an isolated `git worktree` under `.build/` (open a PR or trigger `workflow_dispatch` for macOS). Never switch branches or commit in shared `main`.
- Inspect `git diff` before pushing so no secrets, `docs/`, or unrelated edits reach GitHub.
- Never `git push --force`: append forward commits and delete the temporary branch when done.

## Watching Runs & Reading Logs

Watch asynchronously:

```zsh
gh run list --commit <sha> --limit 1 --json databaseId
gh run watch <id> -i 10 --exit-status
```

- Check `gh run view <id> --json conclusion` before treating a non-zero exit as failure (newer pushes cancel superseded runs).
- Read failed logs via `gh run view <id> --json jobs` and `gh api repos/:owner/:repo/actions/jobs/<job-id>/logs` (`--log-failed` fails under the external boundary).
- Never leave `gh run watch` running when an app restart is pending (it blocks `readyForRestart`).
