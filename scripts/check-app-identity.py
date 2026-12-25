#!/usr/bin/env python3
"""Guard the app's names: every copy of app-identity.json is in sync, and no old name comes back.

Part A compares app-identity.json with the files that must repeat its values (Swift, Web, the Chrome extension, Python
runtimes). Part B scans the paths and text of all tracked and untracked, non-ignored files for the old names.
An old name that must stay needs an entry in `ALLOWED_TOKENS` with its reason. See guides/renaming.md.
"""
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent

# --- Part A: app-identity.json and its copies ---

# Keys whose Swift constant has another name; every other constant has the key's own name.
SWIFT_NAMES = {'name': 'displayName', 'bundleId': 'bundleID'}


def sync_errors(read):
    """Differences between app-identity.json and its copies. `read` returns the text of a repo-relative path."""
    errors = []
    identity = json.loads(read('app-identity.json'))
    display, stable = identity['display'], identity['stableIds']

    def expect(path, label, found, wanted):
        if found != wanted:
            errors.append(f'{path}: {label} is {found!r}, app-identity.json has {wanted!r}')

    def contains(path, *snippets):
        text = read(path)
        errors.extend(f'{path}: missing {snippet!r}' for snippet in snippets if snippet not in text)

    swift = 'Sources/AppCore/AppIdentity.swift'
    constants = dict(re.findall(r'^\s*public static let (\w+) = "([^"]*)"$', read(swift), re.M))
    wanted = {SWIFT_NAMES.get(key, key): value for section in (display, stable) for key, value in section.items()}
    for name in sorted(constants.keys() | wanted.keys()):
        expect(swift, name, constants.get(name), wanted.get(name))

    contains('Package.swift', f'let package = Package(\n    name: "{stable["swiftPackageName"]}"',
             f'.executable(name: "{stable["swiftProductName"]}"')

    name, title, short = display['name'], display['webTitle'], display['webShortName']
    contains('Web/index.html', f'<title>{title}</title>', f'<meta name="apple-mobile-web-app-title" content="{short}" />')
    path = 'Web/public/manifest.webmanifest'
    manifest = json.loads(read(path))
    expect(path, 'name', manifest.get('name'), title)
    expect(path, 'short_name', manifest.get('short_name'), short)
    contains(path, f'your {name} agent chats', f'a new {name} chat')
    contains('Web/public/offline.html', f'<title>{title}</title>', f'{name} needs a connection', f"'{name} нужен интернет")
    contains('Web/public/sw.js', f'<title>{title}</title>', f'<h1>{name}</h1>', f"payload.title : '{name}'")

    path = 'UserChromeExtension/manifest.json'
    manifest = json.loads(read(path))
    expect(path, 'name', manifest.get('name'), '__MSG_extensionName__')
    expect(path, 'action.default_title', manifest.get('action', {}).get('default_title'), '__MSG_appName__')
    for language, key in (('en', 'extensionName'), ('ru', 'extensionNameRu')):
        path = f'UserChromeExtension/_locales/{language}/messages.json'
        messages = json.loads(read(path))
        expect(path, 'appName', messages.get('appName', {}).get('message'), name)
        expect(path, 'extensionName', messages.get('extensionName', {}).get('message'), display[key])
    contains('UserChromeExtension/controller.js', f"export const HOST = '{stable['nativeMessagingHost']}';")

    # Step 3 switches this sender to `restartNotification`.
    contains('ChatDirectoryRuntime/host_tools.py', f'\nRESTART_NOTIFICATION = "{stable["legacyRestartNotification"]}"\n')
    contains('BrowserRuntime/broker.py', f"('{stable['browserIpcPrefix']}' + str(os.getuid()))")
    return errors


# --- Part B: old names ---

# `desk`/`Desk` counts only as the start of a camel-case word: `desktop` and a plain "desk" are ordinary words.
OLD_NAME = re.compile(r'(?i:headroom|context[ _-]?desk|context(?:core|transcript|probe))|[Dd]esk(?=[A-Z])|SWITCHBOARD_DESK_')
# A cheap test that every text with an old name passes.
CANDIDATE = re.compile(rb'(?i:headroom|desk|contextcore|contexttranscript|contextprobe)')
TOKEN_CHARACTER = re.compile(r'[\w.-]')

# Files that may hold any old name.
WHOLE_FILES = {
    'CHANGELOG.md': 'history: published release notes',
    'guides/archive/prompt-budget-baseline-2026-12.md': 'history: archived measurement',
    'design/VISION.md': 'history: design notes',
    'design/PORTABLE_WORK.md': 'history: design notes',
    'design/AGENT_CONTRACT.md': 'history: design notes',
    'Assets/AppIcon/prompt.txt': 'history: the prompt that made the icon',
    'supabase/migrations/202609280005_photo_cleanup_cron.sql': 'an applied migration never changes',
    'Sources/FringeProtocol/FringeProtocol.swift': 'vendored from the Fringe repository',
    'scripts/check-app-identity.py': 'this list',
}

DATA_FOLDER, KEYCHAIN = 'Context Desk', 'ContextDesk.MobileRemote.v1'
DOMAIN, RESTART = 'local.daniil.contextdesk', 'local.daniil.contextdesk.restart-when-idle.v1'
SESSIONS, CODEX_CLIENT = 'contextdesk-sessions', 'context_desk'
WORD = 'headroom'

# Exact tokens one file may hold; any other old name in the same file is an error, and so is an entry that is not used.
ALLOWED_TOKENS = {
    # Active legacy aliases: AppIdentity.swift tells when each one can go.
    'app-identity.json': {DATA_FOLDER, KEYCHAIN, DOMAIN, RESTART, SESSIONS},
    'Sources/AppCore/AppIdentity.swift': {DATA_FOLDER, KEYCHAIN, DOMAIN, RESTART, SESSIONS},
    'ChatDirectoryRuntime/host_tools.py': {RESTART},  # Step 3 switches the sender.
    'Sources/CodexAdapter/CodexConnection.swift': {CODEX_CLIENT},  # Codex client name; Step 3.
    'Sources/ClaudeAdapter/ClaudeIntegration.swift': {SESSIONS},
    'Sources/ACPAdapter/ACPSessionStore.swift': {SESSIONS},
    'scripts/perf/session-decode-bench.py': {SESSIONS},  # Step 3, with the records.
    # The data folder move and the pre-rename caches.
    'Sources/AppCore/BrowserEnvironmentStore.swift': {DATA_FOLDER},
    'Sources/AppCore/BrowserProfileStore.swift': {DATA_FOLDER},
    'Sources/AppCore/LegacyMigration.swift': {DATA_FOLDER},
    'Sources/AppUI/AppEntry.swift': {DATA_FOLDER},
    # Tests that keep the aliases and old stored data working.
    'Tests/AppCoreTests/AgentRoleTests.swift': {DATA_FOLDER, KEYCHAIN},
    'Tests/AppCoreTests/BrowserProfileTests.swift': {DATA_FOLDER},
    'Tests/AppCoreTests/LegacyMigrationTests.swift': {DATA_FOLDER},
    'Tests/AppCoreTests/CodexCompatibilityTests.swift': {CODEX_CLIENT},
    'Tests/AppUITests/ArchiveSummaryTests.swift': {CODEX_CLIENT},
    'Tests/AppUITests/ClaudeInteractiveTests.swift': {SESSIONS},
    'Tests/AppCoreTests/RequestRouteTests.swift': {WORD},  # A route value in old stored chats.
    # Documents that describe the aliases.
    'AGENTS.md': {DATA_FOLDER, KEYCHAIN, DOMAIN},
    'guides/permissions/nono-mediation.md': {KEYCHAIN},
    'guides/renaming.md': {DATA_FOLDER, KEYCHAIN, DOMAIN, RESTART, SESSIONS, CODEX_CLIENT, 'codex-headroom-client'},
    'Skills/verify-app/references/projects.md': {'codex-headroom-client'},  # Step 3 renames the repository folder.
    # The ordinary English word.
    'ChatDirectoryRuntime/_common.py': {WORD},
    'Sources/AppCore/BrowserGuidance.swift': {WORD},
}


def old_names(text):
    """(line, token) of every old name; the token is the whole word around it, so `ContextDeskX` is not `ContextDesk`."""
    found, end = [], 0
    for match in OLD_NAME.finditer(text):
        if match.start() < end:
            continue
        start, end = match.span()
        while start and TOKEN_CHARACTER.match(text[start - 1]):
            start -= 1
        while end < len(text) and TOKEN_CHARACTER.match(text[end]):
            end += 1
        found.append((text.count('\n', 0, start) + 1, text[start:end].strip('.-')))
    return found


def name_errors(files, whole_files=WHOLE_FILES, allowed_tokens=ALLOWED_TOKENS):
    """Old names in `files`, (repo-relative path, bytes) pairs, and allowlist entries that nothing uses."""
    errors, used, seen = [], {}, set()
    for path, data in files:
        seen.add(path)
        if path in whole_files:
            continue
        errors += [f'{path}: old name {token!r} in the path' for _, token in old_names(path)]
        if not CANDIDATE.search(data) or b'\0' in data[:8192]:
            continue
        allowed = allowed_tokens.get(path, set())
        for line, token in old_names(data.decode('utf-8', 'replace')):
            if token in allowed:
                used.setdefault(path, set()).add(token)
            else:
                errors.append(f'{path}:{line}: old name {token!r}')
    errors += [f'{path}: allowlisted file does not exist' for path in sorted((whole_files.keys() | allowed_tokens.keys()) - seen)]
    errors += [f'{path}: allowlisted token {token!r} is not used; remove it' for path, tokens in allowed_tokens.items() if path in seen
               for token in sorted(tokens - used.get(path, set()))]
    return errors


def repository_files(root=ROOT):
    """Tracked and untracked, non-ignored files that exist in the working tree."""
    names = subprocess.run(['git', '-C', str(root), 'ls-files', '-z', '--cached', '--others', '--exclude-standard'],
                           stdout=subprocess.PIPE, check=True).stdout.decode('utf-8', 'surrogateescape').split('\0')
    for name in sorted(set(filter(None, names))):
        path = root / name
        if path.is_file() and not path.is_symlink():
            yield name, path.read_bytes()


def main():
    errors = sync_errors(lambda path: (ROOT / path).read_text(encoding='utf-8')) + name_errors(repository_files())
    if errors:
        print('App identity check failed (see guides/renaming.md):', *errors, sep='\n  ', file=sys.stderr)
        return 1
    print('App identity is in sync and no old names were found.')
    return 0


if __name__ == '__main__':
    sys.exit(main())
