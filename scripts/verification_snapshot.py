#!/usr/bin/env python3
"""Explicit, immutable patch snapshots for the serialized verification checkout.

Callers must hold the verification queue lock while preparing/using the checkout.
Only synchronization after confirmed publication changes the source checkout.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import stat
import sys
import tempfile

if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import changelog
from app_identity import DISPLAY


class SnapshotError(ValueError):
    pass


STATE_DIRECTORY = '.build/verification'
BISECT_DIRECTORY = 'bisect-worktrees'
SAFE_CHECKOUT_ID = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,127}')


def git(repo, *args, env=None, input=None):
    result = subprocess.run(['git', '-C', str(repo), *args], input=input,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    if result.returncode:
        raise SnapshotError(result.stderr.decode(errors='replace').strip())
    return result.stdout


def digest(data):
    return hashlib.sha256(data).hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':')).encode()


def validate_path(path):
    p = PurePosixPath(path)
    if p.parts and p.parts[0] in {'.build', 'build', '.runtime'}:
        raise SnapshotError('Reserved verification/build path: ' + path)
    if not path or p.is_absolute() or '..' in p.parts or '.git' in p.parts or '\\' in path:
        raise SnapshotError('Unsafe patch path: ' + path)


def _validate_tree(repo, tree):
    # Inspect tree paths too. Existing base symlinks are retained; patch-created
    # or modified symlinks are rejected during application.
    for entry in git(repo, 'ls-tree', '-rz', tree).split(b'\0'):
        if not entry:
            continue
        meta, raw_path = entry.split(b'\t', 1)
        validate_path(os.fsdecode(raw_path))
        if meta.split()[0] == b'120000':
            # Existing repository symlinks are allowed; Git's cached apply rejects
            # modifications through them. New/changed links are rejected below.
            continue


def _tree_file(repo, tree, path):
    """(mode, bytes) of a file in a tree, or None when the tree does not have it."""
    entry = git(repo, 'ls-tree', '--full-tree', '-z', tree, '--', path)
    if not entry:
        return None
    mode, _, oid = entry.split(b'\t', 1)[0].decode().split()
    return mode, git(repo, 'cat-file', 'blob', oid)


def _changed_paths(repo, before, after, *paths):
    listed = git(repo, 'diff-tree', '-r', '--no-renames', '--name-only', '-z', before, after, '--', *paths)
    return [os.fsdecode(path) for path in listed.split(b'\0') if path]


def changelog_fragments(repo, before, after):
    """The valid changelog fragments ({path: bytes}) that `after` adds to `before` or changes in it."""
    fragments = {}
    for path in _changed_paths(repo, before, after, changelog.FRAGMENT_DIR):
        found = _tree_file(repo, after, path)
        if found is None:
            continue
        mode, data = found
        try:
            changelog.parse_fragment(path, data, mode)
        except changelog.ChangelogError as error:
            raise SnapshotError(str(error)) from error
        fragments[path] = data
    return fragments


def fold_changelog(repo, base, tree):
    """`tree` with the fragments it adds to `base` moved into CHANGELOG.md; without such fragments, `tree` itself."""
    fragments = changelog_fragments(repo, base, tree)
    if not fragments:
        return tree
    found = _tree_file(repo, tree, 'CHANGELOG.md')
    if found is None or found[0] not in ('100644', '100755'):
        raise SnapshotError('Changelog fragments need a regular CHANGELOG.md')
    try:
        merged = changelog.merge_fragments(found[1].decode('utf-8'), fragments)
    except ValueError as error:
        raise SnapshotError('Cannot fold changelog fragments: ' + str(error)) from error
    with tempfile.TemporaryDirectory(prefix='verification-index-') as temporary:
        changelog_file = Path(temporary) / 'CHANGELOG.md'
        changelog_file.write_bytes(merged.encode('utf-8'))
        blob = git(repo, 'hash-object', '-w', '--path', 'CHANGELOG.md', '--', str(changelog_file)).decode().strip()
        entries = [f'{found[0]} {blob}\tCHANGELOG.md'] + [f'0 {"0" * len(blob)}\t{path}' for path in fragments]
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(temporary) / 'index'))
        git(repo, 'read-tree', tree, env=env)
        git(repo, 'update-index', '-z', '--index-info', env=env, input=('\0'.join(entries) + '\0').encode())
        folded = git(repo, 'write-tree', env=env).decode().strip()
    # Everything except the changelog must stay exactly as it was verified.
    if set(_changed_paths(repo, tree, folded)) - {'CHANGELOG.md', *fragments}:
        raise SnapshotError('Folding changelog fragments changed other files')
    try:
        valid = bool(changelog.unreleased(_tree_file(repo, folded, 'CHANGELOG.md')[1].decode('utf-8')))
    except changelog.ChangelogError as error:
        raise SnapshotError('Folded CHANGELOG.md is invalid: ' + str(error)) from error
    if not valid:
        raise SnapshotError('Folded CHANGELOG.md has an empty Unreleased section')
    return folded


def _validate_task_changelog(repo, base, before, after):
    """Refuse a task at submission when its fragments could not be folded at publication."""
    if not changelog_fragments(repo, before, after):
        return
    if _changed_paths(repo, before, after, 'CHANGELOG.md'):
        raise SnapshotError(f'A task may edit CHANGELOG.md or add {changelog.FRAGMENT_DIR}/*.md, not both')
    fold_changelog(repo, base, after)


def read_commit_stack(repo, commit_range):
    """`(base, tip, commits)` of `<base>..<tip>`, oldest commit first.

    Each commit is a dict with its id, message, patch and `entries`: the `(old_mode, new_mode, path)` it changes.
    A range that is not a linear stack of non-empty commits on top of the base is refused."""
    ends = commit_range.split('..')
    if len(ends) != 2 or '...' in commit_range or any(not end or end.startswith('-') for end in ends):
        raise SnapshotError('The range must be <base>..<tip>: ' + commit_range)
    base, tip = (git(repo, 'rev-parse', '--verify', end + '^{commit}').decode().strip() for end in ends)
    if base == tip:
        raise SnapshotError('The range has no commits: ' + commit_range)
    try:
        git(repo, 'merge-base', '--is-ancestor', base, tip)
    except SnapshotError as error:
        raise SnapshotError(f'The range base {base[:12]} is not an ancestor of {tip[:12]}') from error
    commits = []
    for line in git(repo, 'rev-list', '--reverse', '--topo-order', '--parents', f'{base}..{tip}').decode().splitlines():
        commit, *parents = line.split()
        if len(parents) != 1:
            raise SnapshotError(f'Commit {commit[:12]} is a merge; the range must be linear')
        parent = parents[0]
        fields = git(repo, 'diff-tree', '-r', '--no-renames', '--raw', '-z', parent, commit).split(b'\0')[:-1]
        entries = [(*meta.decode().lstrip(':').split()[:2], os.fsdecode(path)) for meta, path in zip(fields[::2], fields[1::2])]
        if not entries:
            raise SnapshotError(f'Commit {commit[:12]} is empty')
        _validate_task_changelog(repo, base, parent, commit)
        commits.append({
            'commit': commit, 'entries': entries,
            'message': git(repo, '-c', 'log.showSignature=false', 'log', '-1', '--encoding=UTF-8', '--format=%B', commit).decode().strip(),
            'patch': git(repo, 'diff', '--binary', '--no-ext-diff', '--no-textconv', '--no-color', '--no-renames', '--full-index', parent, commit)})
    return base, tip, commits


def check_patches_compatible(repo, head_sha, patch_paths):
    """`(compatible_indices, skipped_indices)` of patches applied in order on `head_sha`, in an isolated index.

    A patch is skipped when it does not apply on top of the head and the compatible patches before it."""
    compatible, skipped = [], []
    with tempfile.TemporaryDirectory(prefix='verification-index-') as temporary:
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(temporary) / 'index'))
        git(repo, 'read-tree', head_sha, env=env)
        for index, path in enumerate(patch_paths):
            data = Path(path).read_bytes()
            try:
                git(repo, 'apply', '--cached', '--check', '-', env=env, input=data)
                git(repo, 'apply', '--cached', '-', env=env, input=data)
            except SnapshotError:
                skipped.append(index)
            else:
                compatible.append(index)
    return compatible, skipped


def check_patch_applies_to_head(repo, head_sha, patch_path):
    """Whether one patch applies to `head_sha`. Neither the working tree nor its index is read or changed."""
    return not check_patches_compatible(repo, head_sha, [patch_path])[1]


def create_snapshot(repo, base, tasks, destination, allow_empty=False):
    """`allow_empty` gives a snapshot of the bare base, for a health check of the base itself."""
    repo, destination = Path(repo).resolve(), Path(destination).resolve()
    if destination.exists():
        raise SnapshotError('Snapshot destination already exists')
    base = git(repo, 'rev-parse', '--verify', base + '^{commit}').decode().strip()
    seen, pinned = set(), []
    for task in tasks:
        task_id = task['id']
        if not isinstance(task_id, str) or not task_id or task_id in seen:
            raise SnapshotError('Task IDs must be unique nonempty strings')
        dependencies = task.get('dependencies', [])
        if any(dep not in seen for dep in dependencies):
            raise SnapshotError('Missing or unordered dependency for ' + task_id)
        data = Path(task['patch']).read_bytes()
        if not data:
            raise SnapshotError('Empty patch for ' + task_id)
        pinned.append((task_id, dependencies, data))
        seen.add(task_id)
    if not pinned and not allow_empty:
        raise SnapshotError('At least one explicit patch is required')
    with tempfile.TemporaryDirectory(prefix='verification-index-') as temporary:
        env = dict(os.environ, GIT_INDEX_FILE=str(Path(temporary) / 'index'))
        git(repo, 'read-tree', base, env=env)
        records, previous = [], base
        for number, (task_id, dependencies, data) in enumerate(pinned):
            # --numstat -z exposes decoded paths (including quoted/non-ASCII
            # names); --cached applies only to the isolated index, never disk.
            stats = git(repo, 'apply', '--numstat', '-z', '-', input=data)
            paths = []
            for record in stats.split(b'\0'):
                if not record:
                    continue
                fields = record.split(b'\t', 2)
                if len(fields) != 3 or not fields[2]:
                    raise SnapshotError('Unsupported patch path encoding')
                path = os.fsdecode(fields[2])
                validate_path(path)
                paths.append(path)
            if not paths:
                raise SnapshotError('Patch has no paths')
            git(repo, 'apply', '--cached', '--check', '-', env=env, input=data)
            git(repo, 'apply', '--cached', '-', env=env, input=data)
            tree = git(repo, 'write-tree', env=env).decode().strip()
            for path in paths:
                entry = git(repo, 'ls-tree', tree, '--', path)
                if entry.startswith(b'120000 '):
                    raise SnapshotError('Patch introduces or modifies symlink: ' + path)
            _validate_task_changelog(repo, base, previous, tree)
            previous = tree
            records.append({'id': task_id, 'dependencies': dependencies,
                            'patch': f'{number:04d}.patch', 'sha256': digest(data), 'paths': paths, 'tree': tree})
        tree = git(repo, 'write-tree', env=env).decode().strip()
    _validate_tree(repo, tree)
    commit_env = dict(os.environ, GIT_AUTHOR_NAME='Verification', GIT_AUTHOR_EMAIL='verification@localhost',
                      GIT_COMMITTER_NAME='Verification', GIT_COMMITTER_EMAIL='verification@localhost',
                      GIT_AUTHOR_DATE='2000-01-01T00:00:00+0000', GIT_COMMITTER_DATE='2000-01-01T00:00:00+0000')
    commit = git(repo, 'commit-tree', tree, '-p', base, env=commit_env,
                 input=b'Immutable verification snapshot\n').decode().strip()
    manifest = {'version': 1, 'base': base, 'tree': tree, 'commit': commit, 'tasks': records}
    manifest['digest'] = digest(canonical(manifest))
    # Keep immutable objects reachable across Git maintenance/GC.
    git(repo, 'update-ref', 'refs/verification/snapshots/' + manifest['digest'], commit)
    destination.mkdir(parents=True)
    for record, (_, _, data) in zip(records, pinned):
        (destination / record['patch']).write_bytes(data)
    (destination / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    return manifest


def verify_snapshot(repo, manifest_path):
    manifest_path = Path(manifest_path)
    manifest = json.loads(manifest_path.read_text())
    unsigned = {key: value for key, value in manifest.items() if key != 'digest'}
    if digest(canonical(unsigned)) != manifest.get('digest') or manifest.get('version') != 1:
        raise SnapshotError('Snapshot manifest changed')
    for task in manifest['tasks']:
        validate_path(task['patch'])
        path = manifest_path.parent / task['patch']
        if path.is_symlink() or digest(path.read_bytes()) != task['sha256']:
            raise SnapshotError('Snapshot patch changed: ' + task['id'])
    actual = git(repo, 'rev-parse', manifest['commit'] + '^{tree}').decode().strip()
    if actual != manifest['tree']:
        raise SnapshotError('Snapshot tree mismatch')
    return manifest


def _is_bisect_checkout(repo, checkout):
    """Both arguments are resolved, so a symlink cannot name a folder elsewhere."""
    return checkout.parent == repo / STATE_DIRECTORY / BISECT_DIRECTORY and bool(SAFE_CHECKOUT_ID.fullmatch(checkout.name))


def prepare_checkout(repo, manifest_path, checkout=None):
    repo = Path(repo).resolve()
    persistent = repo / STATE_DIRECTORY / 'worktree'
    checkout = Path(checkout or persistent).resolve()
    if checkout != persistent and not _is_bisect_checkout(repo, checkout):
        raise SnapshotError('Only the persistent verification worktree or a bisect worktree is allowed')
    manifest = verify_snapshot(repo, manifest_path)
    if checkout.exists():
        if not (checkout / '.git').is_file():
            raise SnapshotError('Integration checkout is not a managed Git worktree')
        common = git(checkout, 'rev-parse', '--path-format=absolute', '--git-common-dir').strip()
        expected = git(repo, 'rev-parse', '--path-format=absolute', '--git-common-dir').strip()
        if common != expected or checkout == repo:
            raise SnapshotError('Integration checkout belongs to another repository')
        if git(checkout, 'status', '--porcelain', '--untracked-files=all').strip():
            raise SnapshotError('Integration checkout has uncommitted changes; preserve for inspection')
        git(checkout, 'checkout', '--detach', manifest['commit'])
    else:
        checkout.parent.mkdir(parents=True, exist_ok=True)
        git(repo, 'worktree', 'add', '--detach', str(checkout), manifest['commit'])
    verify_checkout(repo, manifest_path, checkout)
    return checkout


def cleanup_bisect_checkout(repo, checkout, snapshot_dir=None, snapshot_digest=None):
    """Remove a bisect worktree with its snapshot folder and ref. The persistent worktree is never accepted."""
    repo, checkout = Path(repo).resolve(), Path(checkout).resolve()
    if not _is_bisect_checkout(repo, checkout):
        raise SnapshotError('Only a bisect worktree can be cleaned up: ' + str(checkout))
    if snapshot_dir is not None:
        snapshot_dir = Path(snapshot_dir).resolve()
        if not snapshot_dir.is_relative_to(repo / STATE_DIRECTORY) or snapshot_dir == repo / STATE_DIRECTORY:
            raise SnapshotError('Snapshot folder is outside the verification state: ' + str(snapshot_dir))
    if snapshot_digest is not None and not re.fullmatch(r'[0-9a-f]{64}', snapshot_digest):
        raise SnapshotError('Invalid snapshot digest')
    try:
        git(repo, 'worktree', 'remove', '--force', str(checkout))
    except SnapshotError:
        # A half-made worktree: once its folder is gone, Git drops the record too, if it has one.
        shutil.rmtree(checkout, ignore_errors=True)
        try:
            git(repo, 'worktree', 'remove', '--force', str(checkout))
        except SnapshotError:
            pass
    shutil.rmtree(checkout, ignore_errors=True)
    if snapshot_dir is not None:
        shutil.rmtree(snapshot_dir, ignore_errors=True)
    if snapshot_digest is not None:
        git(repo, 'update-ref', '-d', 'refs/verification/snapshots/' + snapshot_digest)


def verify_checkout(repo, manifest_path, checkout=None):
    checkout = Path(checkout or Path(repo) / STATE_DIRECTORY / 'worktree')
    manifest = verify_snapshot(repo, manifest_path)
    if git(checkout, 'rev-parse', 'HEAD').decode().strip() != manifest['commit']:
        raise SnapshotError('Integration checkout HEAD changed')
    if git(checkout, 'status', '--porcelain', '--untracked-files=all').strip():
        raise SnapshotError('Integration checkout inputs changed')
    return manifest




def bundle_digest(bundle):
    """Hash all bundle bytes, modes, names and symlink targets, without following links."""
    bundle = Path(bundle)
    if bundle.is_symlink() or not bundle.is_dir():
        raise SnapshotError('Artifact must be a real bundle directory')
    root = bundle.resolve()
    entries = []
    for path in sorted(bundle.rglob('*'), key=lambda p: p.relative_to(bundle).as_posix()):
        relative = path.relative_to(bundle).as_posix()
        info = path.lstat()
        mode = stat.S_IMODE(info.st_mode)
        if path.is_symlink():
            target = os.readlink(path)
            try:
                path.resolve().relative_to(root)
            except (ValueError, RuntimeError):
                raise SnapshotError('Bundle symlink escapes artifact: ' + relative)
            entries.append([relative, 'link', mode, target])
        elif stat.S_ISREG(info.st_mode):
            entries.append([relative, 'file', mode, digest(path.read_bytes())])
        elif stat.S_ISDIR(info.st_mode):
            entries.append([relative, 'directory', mode])
        else:
            raise SnapshotError('Unsupported artifact file: ' + relative)
    return digest(canonical(entries))


def verify_build_info(bundle, manifest):
    """Require clean build metadata naming the exact pinned source commit."""
    bundle = Path(bundle)
    info = json.loads((bundle / 'Contents/Resources/build-info.json').read_text())
    commit = info.get('commit')
    if not isinstance(commit, str) or len(commit) < 7 or not manifest['commit'].startswith(commit):
        raise SnapshotError('Artifact build-info does not match snapshot commit')
    if info.get('dirty') is not False:
        raise SnapshotError('Artifact was built from modified snapshot sources')
    if not (bundle / f"Contents/MacOS/{DISPLAY['executableName']}").is_file():
        raise SnapshotError('Artifact executable is missing')
    return info


def publication_plan(repo, manifest_path, messages, expected_remote_base, branch='main', checkout=None):
    """Create ordered commit objects and an explicit CAS publication plan.

    This deliberately does not push or move any local branch. The caller must
    record transport outcomes and must not retry an uncertain push.
    Each commit has the verified tree of its task, with the changelog fragments
    of the batch so far folded into CHANGELOG.md.
    """
    manifest = verify_checkout(repo, manifest_path, checkout)
    if expected_remote_base != manifest['base']:
        raise SnapshotError('Remote baseline differs from verified snapshot base')
    git(repo, 'check-ref-format', 'refs/heads/' + branch)
    parent = manifest['base']
    commits = []
    for task in manifest['tasks']:
        message = messages.get(task['id'], '')
        if not isinstance(message, str) or not message.strip():
            raise SnapshotError('Explicit commit message required for ' + task['id'])
        if 'co-authored-by:' in message.lower():
            raise SnapshotError('Agent attribution is prohibited')
        tree = fold_changelog(repo, manifest['base'], task['tree'])
        commit = git(repo, 'commit-tree', tree, '-p', parent,
                     input=(message.rstrip() + '\n').encode()).decode().strip()
        commits.append({'id': task['id'], 'commit': commit, 'tree': tree})
        parent = commit
    if manifest['tasks'][-1]['tree'] != manifest['tree']:
        raise SnapshotError('Publication tree differs from verified tree')
    return {'snapshot_digest': manifest['digest'], 'expected_remote_base': expected_remote_base,
            'target_ref': 'refs/heads/' + branch, 'commits': commits, 'head': parent,
            'tree': commits[-1]['tree'],
            'push_arguments': ['push', '--force-with-lease=refs/heads/' + branch + ':' + expected_remote_base,
                               'origin', parent + ':refs/heads/' + branch]}



def _write_attempt(path, record):
    # Atomic durable replacement; publication intent must survive process death.
    path = Path(path)
    temporary = path.with_name(path.name + '.tmp')
    with temporary.open('w') as handle:
        json.dump(record, handle, indent=2)
        handle.write('\n')
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temporary, path)
    directory = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def _in_progress_git_operation(repo):
    for marker in ('MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply',
                   'sequencer', 'BISECT_START'):
        path = git(repo, 'rev-parse', '--git-path', marker).decode().rstrip('\n')
        if (repo / path).exists():
            return marker
    return None


def _worktree_matches_tree_entry(repo, rel_path, entry):
    """Whether `repo / rel_path` matches a Git tree entry `(mode, bytes)`, or is absent when `entry` is None."""
    full = repo / rel_path
    if entry is None:
        return not os.path.lexists(full)
    if not os.path.lexists(full):
        return False
    mode, expected = entry
    try:
        info = os.lstat(full)
    except OSError:
        return False
    if mode == '120000':
        return stat.S_ISLNK(info.st_mode) and os.readlink(full).encode('utf-8', 'surrogateescape') == expected
    if mode in ('100644', '100755'):
        if not stat.S_ISREG(info.st_mode):
            return False
        if bool(info.st_mode & 0o111) != (mode == '100755'):
            return False
        try:
            return full.read_bytes() == expected
        except OSError:
            return False
    return False


def _staged_matches_tree_entry(repo, rel_path, entry):
    """Whether the staged index entry for `rel_path` matches `(mode, bytes)` (or is absent when `entry` is None)."""
    raw = git(repo, 'ls-files', '--stage', '-z', '--', rel_path)
    records = [r for r in raw.split(b'\0') if r]
    if entry is None:
        return not records
    if len(records) != 1:
        return False
    meta = records[0].split(b'\t', 1)[0].decode().split()
    if len(meta) < 3 or meta[2] != '0':
        return False
    mode, oid = meta[0], meta[1]
    if mode != entry[0]:
        return False
    return git(repo, 'cat-file', 'blob', oid) == entry[1]


def _stale_changelog_fragments(repo, target_head):
    """Regular `changelog.d/*.md` files in `repo` whose bullets are already present in `target_head:CHANGELOG.md`."""
    found = _tree_file(repo, target_head, 'CHANGELOG.md')
    if found is None or found[0] not in ('100644', '100755'):
        return []
    try:
        unreleased_lines = {line.rstrip() for line in changelog.unreleased(found[1].decode('utf-8')).splitlines()}
    except (changelog.ChangelogError, UnicodeDecodeError):
        return []
    fragment_dir = repo / changelog.FRAGMENT_DIR
    if not fragment_dir.is_dir() or fragment_dir.is_symlink():
        return []
    stale = []
    for path in sorted(fragment_dir.iterdir()):
        if path.is_symlink() or not path.is_file() or path.suffix != '.md':
            continue
        rel = path.relative_to(repo).as_posix()
        try:
            bullets = changelog.parse_fragment(rel, path.read_bytes())
        except (changelog.ChangelogError, OSError):
            continue
        if bullets and all(bullet in unreleased_lines for bullet in bullets):
            stale.append(rel)
    return stale


def inspect_local_sync(repo, target_commit, branch='main'):
    """Classify local working-tree state relative to `target_commit` without mutating the repo."""
    repo = Path(os.fsdecode(git(Path(repo).resolve(), 'rev-parse', '--show-toplevel').rstrip(b'\n')))
    target_head = git(repo, 'rev-parse', '--verify', target_commit + '^{commit}').decode().strip()
    target_ref = 'refs/heads/' + branch
    checked_out = git(repo, 'rev-parse', '--symbolic-full-name', 'HEAD').decode().strip()
    current = git(repo, 'rev-parse', 'HEAD').decode().strip()
    stale_fragments = _stale_changelog_fragments(repo, target_head)
    if checked_out != target_ref:
        return {
            'state': 'blocked',
            'reason': 'The published branch is not checked out',
            'branch': branch,
            'checked_out': checked_out,
            'current_head': current,
            'target_head': target_head,
            'stale_changelog_fragments': stale_fragments,
        }
    marker = _in_progress_git_operation(repo)
    if marker:
        return {
            'state': 'blocked',
            'reason': 'A Git operation is in progress: ' + marker,
            'branch': branch,
            'current_head': current,
            'target_head': target_head,
            'stale_changelog_fragments': stale_fragments,
        }
    if current == target_head:
        return {
            'state': 'synced',
            'branch': branch,
            'head': target_head,
            'current_head': current,
            'target_head': target_head,
            'behind_commits': 0,
            'conflicting_files': [],
            'already_published_files': [],
            'clean_to_update_files': [],
            'stale_changelog_fragments': stale_fragments,
        }
    is_ancestor = subprocess.run(
        ['git', '-C', str(repo), 'merge-base', '--is-ancestor', current, target_head],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ).returncode == 0
    if not is_ancestor:
        return {
            'state': 'blocked',
            'reason': f'Local branch {branch} has diverged from {target_head[:12]}',
            'diverged': True,
            'branch': branch,
            'current_head': current,
            'target_head': target_head,
            'stale_changelog_fragments': stale_fragments,
        }
    behind_commits = int(git(repo, 'rev-list', '--count', f'{current}..{target_head}').decode().strip())
    changed_paths = _changed_paths(repo, current, target_head)
    staged_changed = {
        os.fsdecode(p) for p in
        git(repo, 'diff', '--cached', '--no-renames', '--name-only', '-z', current, '--').split(b'\0')
        if p
    }
    conflicting, already_published, clean_to_update = [], [], []
    for path in changed_paths:
        cur_entry = _tree_file(repo, current, path)
        tgt_entry = _tree_file(repo, target_head, path)
        if path in staged_changed:
            if _staged_matches_tree_entry(repo, path, tgt_entry) and _worktree_matches_tree_entry(repo, path, tgt_entry):
                already_published.append(path)
            else:
                conflicting.append(path)
            continue
        if _worktree_matches_tree_entry(repo, path, tgt_entry):
            already_published.append(path)
        elif _worktree_matches_tree_entry(repo, path, cur_entry):
            clean_to_update.append(path)
        else:
            conflicting.append(path)
    return {
        'state': 'blocked' if conflicting else 'ready',
        'branch': branch,
        'current_head': current,
        'target_head': target_head,
        'behind_commits': behind_commits,
        'conflicting_files': sorted(conflicting),
        'already_published_files': sorted(already_published),
        'clean_to_update_files': sorted(clean_to_update),
        'stale_changelog_fragments': stale_fragments,
    }


def _write_tree_entry_to_worktree(repo, rel_path, entry):
    full = repo / rel_path
    if entry is None:
        if os.path.lexists(full):
            full.unlink()
        parent = full.parent
        while parent != repo and parent.exists():
            try:
                parent.rmdir()
            except OSError:
                break
            parent = parent.parent
        return
    mode, data = entry
    full.parent.mkdir(parents=True, exist_ok=True)
    if mode == '120000':
        if os.path.lexists(full):
            full.unlink()
        os.symlink(os.fsdecode(data), full)
        return
    with tempfile.NamedTemporaryFile('wb', dir=full.parent, prefix='.sync-local-', delete=False) as tmp:
        tmp_path = Path(tmp.name)
        try:
            tmp.write(data)
            tmp.flush()
            os.chmod(tmp_path, 0o755 if mode == '100755' else 0o644)
            os.replace(tmp_path, full)
        except BaseException:
            tmp_path.unlink(missing_ok=True)
            raise


def _prune_stale_fragments(repo, fragments):
    pruned = []
    fragment_root = (repo / changelog.FRAGMENT_DIR).resolve()
    for rel in fragments:
        full = repo / rel
        if full.is_symlink() or not full.is_file():
            continue
        if not full.resolve().is_relative_to(fragment_root):
            continue
        full.unlink()
        pruned.append(rel)
    return pruned


def sync_local_branch_safe(repo, target_ref=None, branch='main', dry_run=False, prune_stale_fragments=False):
    """Safely fast-forward `branch` to `target_ref` while preserving unrelated and conflicting edits.

    Unlike plain `git merge --ff-only`, this handles the mixed case where some files in
    `HEAD..target` already match `target` (already-published copies) while other files are still
    clean at `HEAD`. It never overwrites genuinely conflicting local edits.
    """
    repo = Path(os.fsdecode(git(Path(repo).resolve(), 'rev-parse', '--show-toplevel').rstrip(b'\n')))
    resolved_ref = target_ref or f'origin/{branch}'
    info = inspect_local_sync(repo, resolved_ref, branch=branch)
    if info['state'] == 'synced':
        pruned = _prune_stale_fragments(repo, info['stale_changelog_fragments']) if (prune_stale_fragments and not dry_run) else []
        result = dict(info, pruned_fragments=pruned)
        if info['stale_changelog_fragments'] and not pruned:
            result['note'] = (
                f"Local branch {branch} is already synced; {len(info['stale_changelog_fragments'])} stale "
                'changelog.d/ fragment(s) are already in CHANGELOG.md (pass --prune-stale-fragments to remove).'
            )
        return result
    if info['state'] == 'blocked':
        conflicting = info.get('conflicting_files') or []
        already = info.get('already_published_files') or []
        stale = info.get('stale_changelog_fragments') or []
        if conflicting:
            shown = ', '.join(conflicting[:5]) + ('…' if len(conflicting) > 5 else '')
            reason = (
                f"Local branch {branch} is {info['behind_commits']} commit(s) behind {resolved_ref} "
                f"due to {len(conflicting)} conflicting dirty file(s): {shown}"
            )
            if already:
                reason += f' ({len(already)} other dirty file(s) already match {resolved_ref})'
            next_step = (
                f"Inspect, stash, or restore only the conflicting file(s) ({shown}), then re-run "
                f"`python3 scripts/verify-project.py sync-local --branch {branch}`"
                + (' --prune-stale-fragments' if stale else '')
                + '; do NOT run git reset --hard.'
            )
            return dict(info, reason=reason, next=next_step)
        return info
    if dry_run:
        return dict(
            info,
            state='would_sync',
            next=(f"Run `python3 scripts/verify-project.py sync-local --branch {branch}`"
                  + (' --prune-stale-fragments' if info['stale_changelog_fragments'] else '')
                  + ' to fast-forward safely.'),
        )

    target_ref_full = 'refs/heads/' + branch
    current, target_head = info['current_head'], info['target_head']
    index = Path(os.fsdecode(git(repo, 'rev-parse', '--path-format=absolute', '--git-path', 'index').rstrip(b'\n')))
    lock = index.with_name(index.name + '.lock')
    changed_paths = set(_changed_paths(repo, current, target_head))

    with lock.open('xb') as locked_index:
        remove_lock = True
        try:
            if git(repo, 'symbolic-ref', 'HEAD').decode().strip() != target_ref_full or \
                    git(repo, 'rev-parse', 'HEAD').decode().strip() != current:
                raise SnapshotError('The checked-out branch changed before local synchronization')
            recheck = inspect_local_sync(repo, target_head, branch=branch)
            if recheck['state'] != 'ready':
                raise SnapshotError(recheck.get('reason') or 'Working tree changed before local synchronization')
            with tempfile.TemporaryDirectory(prefix='verification-index-', dir=index.parent) as directory:
                candidate = Path(directory) / 'index'
                shutil.copyfile(index, candidate)
                env = dict(os.environ, GIT_INDEX_FILE=str(candidate))
                git(repo, 'read-tree', '-i', '-m', current, target_head, env=env)
                for rel_path in recheck['clean_to_update_files']:
                    _write_tree_entry_to_worktree(repo, rel_path, _tree_file(repo, target_head, rel_path))
                dirty = {
                    os.fsdecode(p) for p in
                    git(repo, 'diff', '--no-ext-diff', '--name-only', '-z', env=env).split(b'\0')
                    if p
                }
                if changed_paths.intersection(dirty):
                    raise SnapshotError('Working tree still differs from target commit for: ' + ', '.join(sorted(changed_paths.intersection(dirty))))
                with candidate.open('rb') as source:
                    shutil.copyfileobj(source, locked_index)
                locked_index.flush()
                os.fsync(locked_index.fileno())
                remove_lock = False
                try:
                    git(repo, 'update-ref', '-m', 'verification: sync-local fast-forward', target_ref_full, target_head, current)
                except SnapshotError:
                    remove_lock = True
                    raise
                lock.replace(index)
        finally:
            if remove_lock:
                lock.unlink()

    pruned = _prune_stale_fragments(repo, info['stale_changelog_fragments']) if prune_stale_fragments else []
    result = {
        'state': 'synced',
        'branch': branch,
        'head': target_head,
        'previous_head': current,
        'fast_forwarded_commits': info['behind_commits'],
        'updated_files': info['clean_to_update_files'],
        'already_published_files': info['already_published_files'],
        'stale_changelog_fragments': info['stale_changelog_fragments'],
        'pruned_fragments': pruned,
    }
    if info['stale_changelog_fragments'] and not pruned:
        result['note'] = (
            f"Fast-forwarded {branch} by {info['behind_commits']} commit(s); "
            f"{len(info['stale_changelog_fragments'])} stale changelog.d/ fragment(s) remain "
            '(pass --prune-stale-fragments to remove).'
        )
    return result


def _sync_local_branch(repo, plan):
    """Fast-forward the checked-out branch while preserving unpublished edits."""
    repo = Path(os.fsdecode(git(Path(repo).resolve(), 'rev-parse', '--show-toplevel').rstrip(b'\n')))
    base, head, target = plan['expected_remote_base'], plan['head'], plan['target_ref']
    if git(repo, 'rev-parse', '--symbolic-full-name', 'HEAD').decode().strip() != target:
        raise SnapshotError('The published branch is not checked out')
    current = git(repo, 'rev-parse', 'HEAD').decode().strip()
    if current not in (base, head):
        is_ancestor = subprocess.run(
            ['git', '-C', str(repo), 'merge-base', '--is-ancestor', current, head],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        ).returncode == 0
        if is_ancestor:
            behind = git(repo, 'rev-list', '--count', f'{current}..{head}').decode().strip()
            branch = target.removeprefix('refs/heads/')
            raise SnapshotError(
                f'Local branch {branch} is {behind} commit(s) behind {head[:12]} '
                f'(HEAD is {current[:12]}, expected {base[:12]})'
            )
        raise SnapshotError('The local branch moved from the publication base')
    marker = _in_progress_git_operation(repo)
    if marker:
        raise SnapshotError('A Git operation is in progress: ' + marker)

    index = Path(os.fsdecode(git(repo, 'rev-parse', '--path-format=absolute', '--git-path', 'index').rstrip(b'\n')))
    lock = index.with_name(index.name + '.lock')
    if current == head and not lock.exists():
        return {'state': 'synced', 'head': head}

    paths = set(git(repo, 'diff-tree', '-r', '--no-renames', '--name-only', '-z', base, head).split(b'\0')[:-1])
    deleted = git(repo, 'diff-tree', '-r', '--no-renames', '--diff-filter=D', '--name-only', '-z',
                  base, head).split(b'\0')[:-1]
    # Git's ordinary fast-forward rejects unstaged edits even when they already
    # equal the incoming files. Prepare the replacement index under Git's index
    # lock. Two-tree read-tree preserves unrelated staged entries and rejects
    # conflicting ones. No worktree files are written on this path.
    with lock.open('xb') as locked_index:
        remove_lock = True
        try:
            if git(repo, 'symbolic-ref', 'HEAD').decode().strip() != target or \
                    git(repo, 'rev-parse', 'HEAD').decode().strip() != base:
                raise SnapshotError('The checked-out branch changed before local synchronization')
            with tempfile.TemporaryDirectory(prefix='verification-index-', dir=index.parent) as directory:
                candidate = Path(directory) / 'index'
                shutil.copyfile(index, candidate)
                env = dict(os.environ, GIT_INDEX_FILE=str(candidate))
                git(repo, 'read-tree', '-i', '-m', base, head, env=env)
                dirty = set(git(repo, 'diff', '--no-ext-diff', '--name-only', '-z', env=env).split(b'\0')[:-1])
                if not paths.intersection(dirty) and not any(os.path.lexists(repo / os.fsdecode(p)) for p in deleted):
                    with candidate.open('rb') as source:
                        shutil.copyfileobj(source, locked_index)
                    locked_index.flush()
                    os.fsync(locked_index.fileno())
                    remove_lock = False
                    try:
                        git(repo, 'update-ref', '-m', 'verification: fast-forward after publication', target, head, base)
                    except SnapshotError:
                        remove_lock = True
                        raise
                    # If installing the index fails after the ref changed, keep
                    # the prepared index and lock so Git cannot silently proceed.
                    lock.replace(index)
                    return {'state': 'synced', 'head': head}
        finally:
            if remove_lock:
                lock.unlink()

    # The published edits may instead come from a separate checkout. Let Git
    # apply them with its standard checks for overlapping local changes.
    if git(repo, 'symbolic-ref', 'HEAD').decode().strip() != target or \
            git(repo, 'rev-parse', 'HEAD').decode().strip() != base:
        raise SnapshotError('The checked-out branch changed before local synchronization')
    git(repo, 'merge', '--ff-only', '--no-autostash', '--no-overwrite-ignore', head)
    return {'state': 'synced', 'head': head}


def _record_local_sync(repo, attempt_path, record):
    if record.get('local_sync', {}).get('state') != 'synced':
        try:
            record['local_sync'] = _sync_local_branch(repo, record['plan'])
        except (SnapshotError, OSError) as error:
            blocked = {'state': 'blocked', 'reason': str(error)}
            try:
                branch = record['plan']['target_ref'].removeprefix('refs/heads/')
                diag = inspect_local_sync(repo, record['plan']['head'], branch=branch)
                for key in ('current_head', 'target_head', 'behind_commits', 'conflicting_files',
                            'already_published_files', 'stale_changelog_fragments'):
                    if key in diag:
                        blocked[key] = diag[key]
            except Exception:
                pass
            record['local_sync'] = blocked
        _write_attempt(attempt_path, record)
    return record


def publish_plan(repo, plan, attempt_path, remote='origin', runner=None):
    """Publish once after the queue has validated all verification evidence.

    An existing attempt is never replayed, including a failed/unknown attempt.
    Reconciliation can inspect remote state, but only a fresh authorized plan
    can start another publication. Local synchronization starts only after the
    success receipt is durable.
    """
    if not remote or remote.startswith('-') or any(c.isspace() for c in remote):
        raise SnapshotError('Invalid publication remote')
    # Accept only configured remote names; never arbitrary URLs/options.
    remotes = git(repo, 'remote').decode().splitlines()
    if remote not in remotes:
        raise SnapshotError('Publication remote is not configured')
    git(repo, 'check-ref-format', plan['target_ref'])
    if not plan['target_ref'].startswith('refs/heads/'):
        raise SnapshotError('Publication target must be a branch')
    actual_tree = git(repo, 'rev-parse', plan['head'] + '^{tree}').decode().strip()
    if actual_tree != plan['tree']:
        raise SnapshotError('Publication tree changed')
    git(repo, 'merge-base', '--is-ancestor', plan['expected_remote_base'], plan['head'])
    attempt_path = Path(attempt_path)
    attempt_path.parent.mkdir(parents=True, exist_ok=True)
    # O_EXCL makes the attempt itself the publication reservation.
    try:
        fd = os.open(attempt_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        raise SnapshotError('Publication attempt exists; reconcile instead of retrying')
    os.close(fd)
    record = {'version': 1, 'state': 'unknown', 'remote': remote, 'plan': plan}
    _write_attempt(attempt_path, record)
    target = plan['target_ref']
    args = ['git', '-C', str(repo), 'push', '--force-with-lease=' + target + ':' + plan['expected_remote_base'],
            remote, plan['head'] + ':' + target]
    run = runner or subprocess.run
    try:
        result = run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        record['returncode'] = result.returncode
        # Even a nonzero exit may follow remote acceptance and transport loss.
        # Leave it unknown until a separate read confirms the remote ref.
        if result.returncode == 0:
            record['state'] = 'published'
        else:
            record['error'] = result.stderr.decode(errors='replace')[-4000:]
    except (OSError, subprocess.SubprocessError) as error:
        record['error'] = str(error)
    _write_attempt(attempt_path, record)
    if record['state'] == 'published':
        return _record_local_sync(repo, attempt_path, record)
    return record


def remote_tip(repo, remote, ref, runner=None):
    """The commit a remote ref names now, or None when the ref does not exist."""
    result = (runner or subprocess.run)(['git', '-C', str(repo), 'ls-remote', '--refs', remote, ref],
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        raise SnapshotError('Cannot read the remote branch: ' + result.stderr.decode(errors='replace'))
    lines = result.stdout.decode().splitlines()
    return lines[0].split()[0] if len(lines) == 1 else None


def reconcile_publication(repo, attempt_path, runner=None):
    attempt_path = Path(attempt_path)
    record = json.loads(attempt_path.read_text())
    plan = record['plan']
    tip = remote_tip(repo, record['remote'], plan['target_ref'], runner)
    record['observed_remote_tip'] = tip
    if tip == plan['head']:
        record['state'] = 'published'
        _write_attempt(attempt_path, record)
        return _record_local_sync(repo, attempt_path, record)
    if record['state'] == 'published':
        # A subsequent remote update does not erase a confirmed publication.
        _write_attempt(attempt_path, record)
        return record
    if tip == plan['expected_remote_base']:
        record['state'] = 'not_published'
    else:
        record['state'] = 'remote_changed'
    _write_attempt(attempt_path, record)
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', default='.')
    commands = parser.add_subparsers(dest='command', required=True)
    create = commands.add_parser('create')
    create.add_argument('--base', required=True)
    create.add_argument('--tasks', required=True, help='JSON file with ordered explicit task patches')
    create.add_argument('--destination', required=True)
    for name in ('verify', 'prepare', 'check'):
        sub = commands.add_parser(name)
        sub.add_argument('manifest')
        if name != 'verify':
            sub.add_argument('--checkout')
    args = parser.parse_args()
    if args.command == 'create':
        result = create_snapshot(args.repo, args.base, json.loads(Path(args.tasks).read_text()), args.destination)
    elif args.command == 'verify':
        result = verify_snapshot(args.repo, args.manifest)
    elif args.command == 'prepare':
        result = str(prepare_checkout(args.repo, args.manifest, args.checkout))
    else:
        result = verify_checkout(args.repo, args.manifest, args.checkout)
    print(json.dumps(result))


if __name__ == '__main__':
    try:
        main()
    except (SnapshotError, OSError, KeyError, json.JSONDecodeError) as error:
        raise SystemExit(str(error))
