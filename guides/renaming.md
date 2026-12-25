# How to rename the app

`app-identity.json` is the single source of the app's names. It has two sections:

- `display`: names that people see. They can change at any time.
- `stableIds`: identifiers of stored data, permissions and running processes. Each change needs a migration.

Swift reads the values from `Sources/AppCore/AppIdentity.swift`, the scripts from `scripts/app_identity.py`, and the web
client from `Web/src/identity.ts`. Some files cannot import them and repeat the values. `scripts/check-app-identity.py`
fails when a copy differs or when an old name appears.

## A. Change the display name only

Edit these 8 files. Do not change `stableIds`.

1. `app-identity.json`: the `display` section
2. `Sources/AppCore/AppIdentity.swift`: the constants under `// MARK: display`
3. `Web/index.html`: `<title>` and `apple-mobile-web-app-title`
4. `Web/public/manifest.webmanifest`: `name`, `short_name` and the descriptions
5. `Web/public/offline.html`: `<title>` and the English and Russian text
6. `Web/public/sw.js`: `<title>`, `<h1>` and the default notification title
7. `UserChromeExtension/_locales/en/messages.json`
8. `UserChromeExtension/_locales/ru/messages.json`

Keep `webDomain` unless the web client moves to another domain (section B).

These files change the bundle, the executable, the menus, the web client, and the extension's name and popup. Then run the
checks in section C.

**Not covered by the 8 files.** Many sentences in the Mac app still spell the name out, and so do the tab group title in
`UserChromeExtension/controller.js` and the text sent to agents. Nothing breaks while they keep the old name. List them with:

```sh
rg -n '"[^"]*\bSwitchboard\b' Sources --glob '*.swift'
rg -n '\bSwitchboard\b' UserChromeExtension --glob '*.js' --glob '!*.test.js'
```

Replace the name in user-visible text with `AppIdentity.displayName`, in Russian and English. Do not edit prefixes that
recognize messages in old transcripts (for example `Sources/AgentContract/AgentValues.swift`): add the new form beside the old one.

Optional: update prose in `README.md`, `AGENTS.md`, `guides/` and the runtime READMEs.

When `bundleName` changes, the build writes a new bundle beside the old one. The running app does not switch to it: quit the
old app, open the new bundle once, and then delete the old bundle from `build/`.

## B. Change the full identity

Do section A first. Then change `stableIds` in `app-identity.json` and `AppIdentity.swift`, one group at a time, each with
its migration. Keep the old value as a `legacy…` key while stored data or a running build still uses it.

| Identifier | What a new value needs |
| --- | --- |
| `swiftPackageName`, `swiftProductName` | Edit `Package.swift` and `scripts/swift-task.py`. No user data depends on them. |
| `bundleId`, `logSubsystem` | Copy preferences from the old domain at first start. macOS treats the app as new: the user grants Screen Recording, Accessibility, Microphone and Notifications again. Update the literals in `scripts/` and the Fringe repository, which checks the bundle ID of its peer. |
| `dataDirName`, `sandboxDirName`, `cachesDirName`, `logsDirName` | Quit the app, move the folder once, and leave a link at the old path (`LegacyMigration.swift`). Update absolute paths in project settings, access sets and `~/Library/LaunchAgents`. |
| `worktreesDirName`, `worktreeBranchPrefix` | Existing worktrees record absolute paths: keep the old folder until its worktrees are gone. |
| `keychainPrefix`, `mobileRemoteKeychainService` | Copy each item or sign in again. Keep the old names in `KeychainItemRule.reserved`. macOS asks for access again. |
| `mcpPrefix` | Changes every MCP server and tool name. Update role rules, approvals, skills, `AGENTS.md` and saved prompts. |
| `envPrefix` | Update every script, test, launchd job and CI variable. |
| `nativeMessagingHost` | Edit `UserChromeExtension/controller.js`, reinstall the native host from the app's browser settings, reload the extension and pair again. Remove the old host manifest from Chrome's `NativeMessagingHosts` folder. |
| `restartNotification` | Listen to both names first. Switch the senders only when no running build knows just the old name. |
| `claudeSessionsDir` | Move the session records and update `scripts/perf/session-decode-bench.py`. |
| `browserIpcPrefix` | Edit `BrowserRuntime/broker.py`. Close all agent browsers first: an old broker listens at the old path. |

Steps outside the repository, by hand:

1. **launchd:** run `scripts/install-nightly-tests.sh --uninstall` and `scripts/install-keepalive.sh --uninstall` before the
   change, and install the jobs again after it.
2. **GitHub and local folder:** rename the repository and update the remotes. To rename the local folder safely without
   breaking linked worktrees, Claude memory or LaunchAgents, run `scripts/relocate-repo.py --dry-run` first, quit the
   app (`Cmd+Q`), run `--apply` from a regular Terminal outside the repo (`cd ~`), open the moved app, choose the new
   folder via "Choose moved folder...", and check with `--verify` (`--rollback` moves it back).
3. **Vercel:** rename the project and add the new domain. Keep the old domain as a redirect: installed web apps and push
   subscriptions belong to the old origin, so users install and subscribe again.
4. **Supabase:** add the new domain to the allowed redirect URLs before the switch. Do not edit applied migrations.
5. **Other projects:** search Fringe, personal instructions and skills for the old name.

## C. Check the result

```sh
python3 -B scripts/check-app-identity.py
python3 -B scripts/test-app-identity.py
(cd Web && npm test && npm run build)
(cd UserChromeExtension && npm test)
zsh scripts/test.sh --filter AppIdentitySyncTests
```

After a rename, add the previous name to `OLD_NAME` and `CANDIDATE` in `scripts/check-app-identity.py`.

The check allows an old name only in these places:

- **History:** the changelog, archived guides, design notes, the icon prompt and applied migrations.
- **Vendored code:** `Sources/FringeProtocol/FringeProtocol.swift`.
- **Active aliases:** `Context Desk` (data and cache folders), `ContextDesk.MobileRemote.v1` (Keychain),
  `local.daniil.contextdesk` (preferences), `local.daniil.contextdesk.restart-when-idle.v1` (restart request),
  `contextdesk-sessions` (Claude session records) and `context_desk` (Codex client name).
- **Repository folder:** `codex-headroom-client` in `Skills/verify-app/references/projects.md`, until the folder is renamed.
- **Tests** of the aliases and of old stored data.

`WHOLE_FILES` and `ALLOWED_TOKENS` in `scripts/check-app-identity.py` hold the exact list. In a file with allowed tokens any
other old name still fails, and an entry that nothing uses must be removed.
