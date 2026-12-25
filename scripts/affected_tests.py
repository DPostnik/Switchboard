"""Select Swift test files likely affected by uncommitted (or since-BASE) changes.

Heuristic, not a proof: the nightly full run is the safety net. A changed test
file is always selected. For a changed source file, the declarations touched
by each diff hunk (the nearest enclosing func/property/type) are looked up by
name in the test sources. Build-graph changes select the full suite.

`paths` limits the selection to the task's own files (files or folders): in a
shared working tree other chats' uncommitted edits would otherwise widen it,
often to the full suite.
"""
from pathlib import Path
import re
import subprocess

TEST_DIRS = (Path('Tests/ContextCoreTests'), Path('Tests/ContextDeskTests'))
# Any of these changing can affect every target; run everything.
GLOBAL = ('Package.swift', 'Package.resolved', 'scripts/swift-task.py', 'scripts/affected_tests.py', 'Sources/CSQLite/', 'Tests/TestSupport/')
DECL = re.compile(
    r'^(?P<indent>\s*)(?:@\w+(?:\([^)]*\))?\s+)*'
    r'(?:(?:public|internal|private|fileprivate|package|open|final|static|class|nonisolated|override|mutating|convenience|required|indirect|lazy|weak|unowned)(?:\([^)]*\))?\s+)*'
    r'(?P<kind>struct|class|enum|actor|protocol|extension|func|var|let|init|typealias)\b\s*(?P<name>[A-Za-z_]\w*)?')
# Tests that read data or follow code by path rather than by declaration name: an adapter change, a new
# protocol snapshot or a snapshot script change re-checks the declared protocol surface (cheap, no processes).
PATH_TESTS = {
    'Sources/CodexAdapter/': ['CompatibilitySnapshotTests'],
    'Sources/ClaudeAdapter/': ['CompatibilitySnapshotTests'],
    'Sources/ACPAdapter/': ['ACPSnapshotTests', 'ACPIntegrationTests'],
    'Tests/Fixtures/compat/': ['CompatibilitySnapshotTests', 'ACPSnapshotTests'],
    'Tests/Fixtures/acp/': ['ACPIntegrationTests'],
    'scripts/compat-snapshot.py': ['CompatibilitySnapshotTests', 'ACPSnapshotTests'],
    # Registry behaviour is derived from the profiles' traits (for example `chatSearchAgent` from a trait set), so a
    # profile edit changes it without naming anything the registry tests reference.
    'Sources/ContextDesk/AgentIntegrationFactory.swift': ['AgentRegistryTests'],
    'ChatDirectoryRuntime/': ['ChatDirectoryTests', 'ChatSearchIndexTests', 'AppRestartTests', 'ACPIntegrationTests', 'CodexClientTests', 'ClaudeInteractiveTests', 'AntigravityToolGuidanceTests'],
    'PERMISSIONS.md': ['PermissionsDocSyncTests'],
    'guides/permissions/': ['PermissionsDocSyncTests'],
    'Sources/ContextCore/AgentRoles.swift': ['PermissionsDocSyncTests'],
    'Sources/ContextCore/AccessPresets.swift': ['PermissionsDocSyncTests'],
    'Sources/ContextCore/ExternalSandbox.swift': ['PermissionsDocSyncTests'],
    'Sources/ContextCore/ChatDirectory.swift': ['PermissionsDocSyncTests'],
    'Sources/ContextCore/SwitchboardMCPServers.swift': ['PermissionsDocSyncTests'],
}
COMMON = {'body', 'init', 'main', 'description', 'hash', 'encode', 'decode', 'value', 'state', 'title', 'text', 'name', 'path', 'items', 'error', 'result', 'update', 'start', 'stop', 'reset', 'load', 'save', 'Self'}
WORD_TOKEN = re.compile(r'\w+')
MEMBER_TOKEN = re.compile(r'\.(\w+)|(?<![\w.])(\w+)\(')


def git(*args):
    return subprocess.run(['git', *args], capture_output=True, text=True, check=True).stdout


def changed_files(base, paths=None):
    names = set(git('diff', '--name-only', base, '--').split())
    names |= set(git('ls-files', '--others', '--exclude-standard').split())
    if paths:
        scopes = [p.rstrip('/') for p in paths]
        names = {n for n in names if any(n == s or n.startswith(s + '/') for s in scopes)}
    return sorted(names)


def changed_lines(base, path):
    """New-file line numbers touched by the diff; deletions map to their position."""
    return changed_lines_map(base, [path]).get(path, set())


def changed_lines_map(base, paths):
    """Batched new-file line numbers touched by the diff across tracked files."""
    if not paths:
        return {}
    result = {path: set() for path in paths}
    current = None
    diff = git('-c', 'core.quotePath=false', 'diff', '-U0', '--no-renames', '--no-ext-diff', base, '--', *paths)
    for line in diff.splitlines():
        if line.startswith('+++ b/'):
            current = line[6:]
        elif line.startswith('+++ '):
            current = None
        elif current in result and line.startswith('@@ '):
            match = re.match(r'^@@ -\S+ \+(\d+)(?:,(\d+))? @@', line)
            if match:
                start, count = int(match[1]), int(match[2] or 1)
                result[current].update(range(start, start + max(count, 1)))
    return result


def declarations(lines):
    """(line index, indent, kind, name) for member-level declarations."""
    found = []
    for index, line in enumerate(lines):
        match = DECL.match(line)
        if not match:
            continue
        indent = len(match['indent'].expandtabs(4))
        # Locals inside function bodies are not API that tests reference.
        if match['kind'] in ('var', 'let') and indent > 4:
            continue
        found.append((index, indent, match['kind'], match['name']))
    return found


def touched_names(path, numbers):
    lines = Path(path).read_text(errors='replace').splitlines()
    decls = declarations(lines)
    if numbers is None:  # new file: everything it declares
        return {name for _, _, kind, name in decls if name and kind != 'extension'}
    names = set()
    for number in numbers:
        before = [d for d in decls if d[0] <= number - 1]
        if not before:
            continue
        _, indent, kind, name = before[-1]
        if kind in ('init', 'extension') or not name:
            # Use the enclosing type for initializers and extension-level edits.
            outer = [d for d in before if d[1] < indent and d[2] in ('struct', 'class', 'enum', 'actor', 'protocol', 'extension') and d[3]]
            name = outer[-1][3] if outer else None
        if name:
            names.add(name)
    return names


def select(base='HEAD', paths=None):
    """Return (test file stems, reason). Stems None means run the full suite."""
    files = changed_files(base, paths)
    if not files:
        return [], f'no changes relative to {base}' + (' in the given paths' if paths else '')
    if any(f == g or (g.endswith('/') and f.startswith(g)) for f in files for g in GLOBAL):
        return None, 'build configuration changed'
    test_files = sorted(path for folder in TEST_DIRS for path in folder.glob('*.swift'))
    test_stems = {path.stem for path in test_files}
    test_prefixes = tuple(str(folder) + '/' for folder in TEST_DIRS)
    selected = {Path(f).stem for f in files if f.startswith(test_prefixes) and f.endswith('.swift') and Path(f).exists()}
    names = set()
    tracked = set(git('ls-files').split())
    tracked_swift = [f for f in files if Path(f).is_file() and f.startswith('Sources/') and f.endswith('.swift') and f in tracked]
    diffs = changed_lines_map(base, tracked_swift)
    for f in files:
        for prefix, stems in PATH_TESTS.items():
            if f == prefix or (prefix.endswith('/') and f.startswith(prefix)):
                selected.update(stem for stem in stems if stem in test_stems)
        if not Path(f).is_file():
            continue
        if f.startswith('Sources/') and f.endswith('.swift'):
            names |= touched_names(f, diffs[f] if f in diffs else None)
            stem = Path(f).stem + 'Tests'
            if stem in test_stems:
                selected.add(stem)
        elif not f.startswith(test_prefixes):
            # Resources (skills, browser runtime, plugins) are referenced by file name.
            names.add(Path(f).name)
    names = {n for n in names if len(n) >= 4 and n not in COMMON}
    if names:
        sources = {test.stem: test.read_text(errors='replace') for test in test_files}
        word_names = {n for n in names if WORD_TOKEN.fullmatch(n)}
        member_names = {n for n in word_names if n[0].islower()}
        ident_names = word_names - member_names
        member_hits = {n: set() for n in member_names}
        ident_hits = {n: set() for n in ident_names}
        for stem, text in sources.items():
            if member_names:
                for dot, call in MEMBER_TOKEN.findall(text):
                    token = dot or call
                    if token in member_hits:
                        member_hits[token].add(stem)
            if ident_names:
                for token in set(WORD_TOKEN.findall(text)):
                    if token in ident_hits:
                        ident_hits[token].add(stem)
        for name in names:
            if name in member_hits:
                hits = member_hits[name]
            elif name in ident_hits:
                hits = ident_hits[name]
            else:
                if name[0].islower() and '.' not in name:
                    pattern = re.compile(r'\.' + re.escape(name) + r'(?!\w)|(?<![\w.])' + re.escape(name) + r'\(')
                else:
                    pattern = re.compile(r'(?<!\w)' + re.escape(name) + r'(?!\w)')
                hits = {stem for stem, text in sources.items() if name in text and pattern.search(text)}
            # A lowercase member found in most files is a generic word, not a dependency.
            if name[0].islower() and len(hits) * 10 > len(test_files) * 4:
                continue
            selected |= hits
    if len(selected) * 10 >= len(test_files) * 7:
        return None, f'{len(selected)}/{len(test_files)} test files affected'
    return sorted(selected), f'{len(selected)}/{len(test_files)} test files affected'


if __name__ == '__main__':
    import sys
    stems, reason = select(sys.argv[1] if len(sys.argv) > 1 else 'HEAD', sys.argv[2:] or None)
    print(reason)
    print('\n'.join(stems) if stems is not None else '(full suite)')
