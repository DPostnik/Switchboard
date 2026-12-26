#!/usr/bin/env python3
"""Fast pre-test lint for Switchboard: repo static checks + changed-files Swift lint.

Runs in <1s without compiling Swift. Uses `swiftlint` with `.swiftlint.yml` when
installed; otherwise falls back to lightweight pattern checks mirroring the
config's warning-only rules so agents always get immediate feedback before
invoking `scripts/test.sh`.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
CONFIG = ROOT / '.swiftlint.yml'
FILE_LENGTH_WARNING = 1000

STATIC_CHECKS = (
    ('check-agent-boundary.py', ['python3', '-B', 'scripts/check-agent-boundary.py']),
    ('check-app-identity.py', ['python3', '-B', 'scripts/check-app-identity.py']),
)

# Line-level fallback rules (comments skipped). Full AST rules (`force_unwrapping`,
# `function_body_length`, `cyclomatic_complexity`) run when `swiftlint` is installed.
FALLBACK_LINE_RULES = (
    ('force_try', re.compile(r'\btry!'), None,
     'Avoid force try (`try!`); propagate or handle errors explicitly.'),
    ('force_cast', re.compile(r'\bas!'), None,
     'Avoid force cast (`as!`); use conditional cast (`as?`).'),
    ('avoid_async_after', re.compile(r'\basyncAfter\s*\('), None,
     'Avoid DispatchQueue.asyncAfter workarounds; prefer structured concurrency or event-driven callbacks.'),
    ('ui_task_sleep', re.compile(r'\bTask\.sleep\b'), 'Sources/AppUI/',
     'Review Task.sleep in AppUI; avoid timing workarounds when state or lifecycle events can drive updates.'),
)
EMPTY_CATCH_RE = re.compile(r'\bcatch\s*\{\s*\}')


def git_changed_swift_files(base='HEAD', paths=None, root=ROOT):
    """Return sorted repo-relative changed/untracked Sources/**/*.swift paths."""
    env_cmd = ['git', '-C', str(root)]
    diff_out = subprocess.run(
        env_cmd + ['diff', '--name-only', base, '--'],
        capture_output=True, text=True, check=True,
    ).stdout
    untracked_out = subprocess.run(
        env_cmd + ['ls-files', '--others', '--exclude-standard'],
        capture_output=True, text=True, check=True,
    ).stdout
    names = set(diff_out.split()) | set(untracked_out.split())
    if paths:
        scopes = [p.rstrip('/') for p in paths]
        names = {n for n in names if any(n == s or n.startswith(s + '/') for s in scopes)}
    return sorted(
        n for n in names
        if n.startswith('Sources/') and n.endswith('.swift') and (root / n).is_file()
    )


def all_swift_files(root=ROOT):
    return sorted(
        str(p.relative_to(root))
        for p in (root / 'Sources').rglob('*.swift')
        if p.is_file()
    )


def _strip_line_comment(line):
    in_str = False
    escaped = False
    i = 0
    while i < len(line):
        ch = line[i]
        if in_str:
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == '/' and i + 1 < len(line) and line[i + 1] == '/':
                return line[:i]
        i += 1
    return line


def lint_swift_fallback(rel_paths, root=ROOT):
    """Lightweight zero-dependency fallback mirroring `.swiftlint.yml` warning rules."""
    warnings = []
    for rel in rel_paths:
        path = root / rel
        if not path.is_file():
            continue
        text = path.read_text(encoding='utf-8', errors='replace')
        lines = text.splitlines()
        code_lines = [ln for ln in lines if ln.strip() and not ln.lstrip().startswith('//')]
        if len(code_lines) > FILE_LENGTH_WARNING:
            warnings.append(
                f'{rel}:{len(lines)}: warning: [file_length] '
                f'File has {len(code_lines)} non-comment lines (threshold: {FILE_LENGTH_WARNING}).'
            )
        for idx, raw_line in enumerate(lines, 1):
            stripped = raw_line.lstrip()
            if stripped.startswith('//') or stripped.startswith('*'):
                continue
            code = _strip_line_comment(raw_line)
            for rule, pattern, prefix, message in FALLBACK_LINE_RULES:
                if prefix and not rel.startswith(prefix):
                    continue
                if pattern.search(code):
                    warnings.append(f'{rel}:{idx}: warning: [{rule}] {message}')
        for match in EMPTY_CATCH_RE.finditer(text):
            line_no = text.count('\n', 0, match.start()) + 1
            raw_line = lines[line_no - 1] if line_no <= len(lines) else ''
            if not raw_line.lstrip().startswith('//'):
                warnings.append(
                    f'{rel}:{line_no}: warning: [empty_catch] '
                    'Avoid empty catch blocks; log or handle the error explicitly.'
                )
    return warnings


def run_static_checks(root=ROOT):
    for label, cmd in STATIC_CHECKS:
        res = subprocess.run(cmd, cwd=root, capture_output=True, text=True)
        if res.returncode != 0:
            if res.stdout:
                print(res.stdout, end='', file=sys.stderr)
            if res.stderr:
                print(res.stderr, end='', file=sys.stderr)
            print(f'Static check failed: {label}', file=sys.stderr)
            return res.returncode
    return 0


def run_swiftlint(rel_paths, root=ROOT, swiftlint_bin=None):
    binary = swiftlint_bin or shutil.which('swiftlint')
    if not binary:
        return None
    cmd = [binary, 'lint', '--config', str(root / '.swiftlint.yml'), '--quiet', '--', *rel_paths]
    res = subprocess.run(cmd, cwd=root, capture_output=True, text=True)
    output = (res.stdout + res.stderr).strip()
    lines = [ln for ln in output.splitlines() if ln.strip()]
    return res.returncode, lines


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument('--changed', action='store_true', default=True,
                       help='Lint changed/untracked Sources/**/*.swift relative to --base (default)')
    scope.add_argument('--all', action='store_true',
                       help='Lint all Sources/**/*.swift files')
    parser.add_argument('--base', default='HEAD', help='Git revision for --changed (default: HEAD)')
    parser.add_argument('--paths', nargs='+', default=None, metavar='PATH',
                        help='Limit --changed (or direct files) to these files or folders')
    parser.add_argument('--no-static', action='store_true',
                        help='Skip check-agent-boundary.py and check-app-identity.py')
    parser.add_argument('--strict', action='store_true',
                        help='Exit non-zero if any Swift lint warnings are reported')
    args = parser.parse_args(argv)

    if not args.no_static:
        rc = run_static_checks(ROOT)
        if rc != 0:
            return rc

    if args.all:
        targets = all_swift_files(ROOT)
    elif args.paths and all((ROOT / p).is_file() and p.endswith('.swift') for p in args.paths):
        # Allow passing explicit Swift files directly even if already committed.
        targets = sorted({p for p in args.paths if p.startswith('Sources/')})
    else:
        targets = git_changed_swift_files(base=args.base, paths=args.paths, root=ROOT)

    if not targets:
        print('lint-swift: static checks passed; no changed Sources/**/*.swift files to lint.')
        return 0

    swiftlint_result = run_swiftlint(targets, ROOT)
    if swiftlint_result is not None:
        rc, lines = swiftlint_result
        for line in lines:
            print(line)
        print(f'lint-swift: swiftlint checked {len(targets)} file(s), {len(lines)} finding(s).')
        if args.strict and (lines or rc != 0):
            return 1
        return 0

    warnings = lint_swift_fallback(targets, ROOT)
    for line in warnings:
        print(line)
    print(
        f'lint-swift: checked {len(targets)} file(s) with Python fallback ({len(warnings)} warning(s)); '
        'install swiftlint (`brew install swiftlint`) for full .swiftlint.yml rules.'
    )
    if args.strict and warnings:
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
