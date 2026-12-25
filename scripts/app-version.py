#!/usr/bin/env python3
"""Print the app version: the release in VERSION plus one patch step per first-parent commit since that release.

VERSION changes only with a release (`scripts/release.sh`), so commits, rebases and squashes never conflict on it.
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path


class VersionError(Exception):
    pass


def git(repo, *args):
    """Trimmed output, or None when git fails."""
    result = subprocess.run(['git', '-C', str(repo), *args], capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else None


def compute(repo, ref='HEAD', allow_shallow_fallback=False):
    commit = git(repo, 'rev-parse', '--verify', '--quiet', f'{ref}^{{commit}}')
    if not commit:
        raise VersionError(f'{ref} is not a commit in {repo}')
    committed = git(repo, 'show', f'{commit}:VERSION')
    base_version = committed
    if ref == 'HEAD':
        try:
            base_version = (Path(repo) / 'VERSION').read_text().strip()
        except OSError as error:
            raise VersionError(f'cannot read VERSION: {error}')
    match = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)', base_version or '')
    if not match:
        raise VersionError(f'VERSION at {ref} is not X.Y.Z: {base_version!r}')

    base, shallow_fallback = commit, False
    if base_version == committed:
        base = git(repo, 'rev-parse', '--verify', '--quiet', f'refs/tags/v{base_version}^{{commit}}')
        if not base or git(repo, 'merge-base', '--is-ancestor', base, commit) is None:
            base = git(repo, 'rev-list', '-1', '--first-parent', commit, '--', 'VERSION')
            # The oldest commit of a shallow clone has no parent there, so git reports every file as added in it.
            if (git(repo, 'rev-parse', '--is-shallow-repository') == 'true'
                    and not git(repo, 'show', '-s', '--format=%P', base)):
                if not allow_shallow_fallback:
                    raise VersionError(f'the shallow clone does not contain release {base_version}; '
                                       'run: git fetch --unshallow --tags')
                base, shallow_fallback = commit, True
    count = git(repo, 'rev-list', '--count', '--first-parent', f'{base}..{commit}')
    if count is None:
        raise VersionError(f'git cannot count commits from {base} to {commit}')
    major, minor, patch = map(int, match.groups())
    return {
        'version': f'{major}.{minor}.{patch + int(count)}',
        'baseVersion': base_version,
        'baseCommit': None if shallow_fallback else base,
        'commit': commit,
        'commitsSinceBase': int(count),
        'shallowFallback': shallow_fallback,
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument('--ref', default='HEAD', help='commit to describe; only HEAD sees an uncommitted VERSION')
    parser.add_argument('--json', action='store_true')
    parser.add_argument('--allow-shallow-fallback', action='store_true',
                        help='print VERSION unchanged when a shallow clone lacks the release commit')
    args = parser.parse_args(argv)
    try:
        result = compute(args.repo, args.ref, args.allow_shallow_fallback)
    except (VersionError, OSError) as error:
        print(f'app-version: {error}', file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2) if args.json else result['version'])
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
