#!/usr/bin/env python3
"""Lightweight Git fixtures; no app build or shared Swift cache."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('snapshot', Path(__file__).with_name('verification_snapshot.py'))
snapshot = importlib.util.module_from_spec(spec)
spec.loader.exec_module(snapshot)


class SnapshotFixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='snapshot-tests-')
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name) / 'repo'
        self.repo.mkdir()
        self.git('init', '-q')
        self.git('symbolic-ref', 'HEAD', 'refs/heads/main')
        self.git('config', 'user.name', 'Fixture')
        self.git('config', 'user.email', 'fixture@localhost')
        self.git('remote', 'add', 'origin', '/nonexistent/snapshot-fixture.git')
        (self.repo / '.gitignore').write_text('.build/\n')
        (self.repo / 'file').write_text('base\n')
        self.git('add', '.gitignore', 'file')
        self.git('commit', '-qm', 'base')
        self.base = self.git('rev-parse', 'HEAD').strip()

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.repo), *args], stderr=subprocess.PIPE).decode()

    def patch(self, name='change.patch', before='base', after='changed'):
        path = Path(self.temp.name) / name
        path.write_text(f'diff --git a/file b/file\n--- a/file\n+++ b/file\n@@ -1 +1 @@\n-{before}\n+{after}\n')
        return str(path)

    def create(self, tasks=None):
        destination = Path(self.temp.name) / 'snapshot'
        snapshot.create_snapshot(self.repo, self.base,
                                 tasks or [{'id': 'one', 'patch': self.patch()}], destination)
        return destination / 'manifest.json'


class SnapshotTests(SnapshotFixture):
    def test_preserves_dirty_workspace_and_index(self):
        (self.repo / 'file').write_text('unrelated\n')
        self.git('add', 'file')
        original_index = self.git('write-tree')
        manifest = self.create()
        checkout = snapshot.prepare_checkout(self.repo, manifest)
        self.assertEqual((checkout / 'file').read_text(), 'changed\n')
        self.assertEqual((self.repo / 'file').read_text(), 'unrelated\n')
        self.assertEqual(self.git('write-tree'), original_index)
        self.assertEqual(snapshot.prepare_checkout(self.repo, manifest), checkout)
        (checkout / 'file').write_text('drift\n')
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.verify_checkout(self.repo, manifest)

    def test_new_file_and_tamper(self):
        patch = Path(self.temp.name) / 'new.patch'
        patch.write_text('diff --git a/new b/new\nnew file mode 100644\n--- /dev/null\n+++ b/new\n@@ -0,0 +1 @@\n+new\n')
        manifest = self.create([{'id': 'new', 'patch': str(patch)}])
        checkout = snapshot.prepare_checkout(self.repo, manifest)
        self.assertEqual((checkout / 'new').read_text(), 'new\n')
        (manifest.parent / '0000.patch').write_text('tampered')
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.verify_snapshot(self.repo, manifest)

    def test_ordered_dependencies(self):
        first = self.patch()
        second = self.patch('second.patch', 'changed', 'finished')
        manifest = self.create([{'id': 'one', 'patch': first},
                                {'id': 'two', 'patch': second, 'dependencies': ['one']}])
        checkout = snapshot.prepare_checkout(self.repo, manifest)
        self.assertEqual((checkout / 'file').read_text(), 'finished\n')

    def test_missing_dependency_and_conflict(self):
        with self.assertRaises(snapshot.SnapshotError):
            self.create([{'id': 'one', 'patch': self.patch(), 'dependencies': ['missing']}])
        with self.assertRaises(snapshot.SnapshotError):
            self.create([{'id': 'one', 'patch': self.patch()}, {'id': 'two', 'patch': self.patch()}])

    def test_traversal_and_symlink(self):
        for path in ['../escape', '/absolute', '.git/config', 'a/../../escape', 'a\\escape', '.build/state', 'build/app', '.runtime/lock']:
            with self.assertRaises(snapshot.SnapshotError):
                snapshot.validate_path(path)
        patch = Path(self.temp.name) / 'link.patch'
        patch.write_text('diff --git a/link b/link\nnew file mode 120000\n--- /dev/null\n+++ b/link\n@@ -0,0 +1 @@\n+/tmp\n')
        with self.assertRaises(snapshot.SnapshotError):
            self.create([{'id': 'link', 'patch': str(patch)}])

    def test_publication_plan_preserves_local_refs_and_dirty_index(self):
        manifest_path = self.create()
        snapshot.prepare_checkout(self.repo, manifest_path)
        (self.repo / 'file').write_text('staged local work\n')
        self.git('add', 'file')
        original_index = self.git('write-tree')
        plan = snapshot.publication_plan(self.repo, manifest_path, {'one': 'Fix fixture'}, self.base)
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), self.base)
        self.assertEqual(self.git('write-tree'), original_index)
        self.assertEqual(self.git('rev-parse', plan['head'] + '^{tree}').strip(), plan['tree'])
        self.assertIn('--force-with-lease=refs/heads/main:' + self.base, plan['push_arguments'])
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.publication_plan(self.repo, manifest_path, {'one': 'Fix'}, '0' * 40)

    def test_publication_intent_is_durable_and_unknown_not_replayed(self):
        manifest_path = self.create()
        snapshot.prepare_checkout(self.repo, manifest_path)
        plan = snapshot.publication_plan(self.repo, manifest_path, {'one': 'Fix'}, self.base)
        attempt = Path(self.temp.name) / 'attempt.json'
        calls = []

        def lost_transport(args, **kwargs):
            import json
            self.assertEqual(json.loads(attempt.read_text())['state'], 'unknown')
            calls.append(args)
            raise OSError('lost transport')

        result = snapshot.publish_plan(self.repo, plan, attempt, runner=lost_transport)
        self.assertEqual(result['state'], 'unknown')
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), self.base)
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.publish_plan(self.repo, plan, attempt, runner=lost_transport)
        self.assertEqual(len(calls), 1)

        def remote_accepted(args, **kwargs):
            self.assertIn('ls-remote', args)
            return subprocess.CompletedProcess(args, 0, (plan['head'] + '\trefs/heads/main\n').encode(), b'')

        result = snapshot.reconcile_publication(self.repo, attempt, runner=remote_accepted)
        self.assertEqual(result['state'], 'published')
        self.assertEqual(result['local_sync']['state'], 'synced')
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), plan['head'])
        self.assertEqual(self.git('status', '--porcelain'), '')

    def test_success_clears_published_edits_and_preserves_other_staged_and_unstaged_work(self):
        other = self.repo / 'other'
        other.write_text('original\n')
        self.git('add', 'other')
        self.git('commit', '-qm', 'add unrelated file')
        self.base = self.git('rev-parse', 'HEAD').strip()
        manifest = self.create()
        snapshot.prepare_checkout(self.repo, manifest)
        plan = snapshot.publication_plan(self.repo, manifest, {'one': 'Fix'}, self.base)
        (self.repo / 'file').write_text('changed\n')
        other.write_text('staged\n')
        self.git('add', 'other')
        other.write_text('unstaged\n')
        (self.repo / 'untracked').write_text('untracked\n')

        result = snapshot.publish_plan(self.repo, plan, Path(self.temp.name) / 'attempt.json',
                                       runner=lambda args, **kwargs: subprocess.CompletedProcess(args, 0))
        self.assertEqual(result['local_sync'], {'state': 'synced', 'head': plan['head']})
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), plan['head'])
        self.assertEqual(self.git('status', '--porcelain'), 'MM other\n?? untracked\n')
        self.assertEqual(self.git('show', ':other'), 'staged\n')
        self.assertEqual(other.read_text(), 'unstaged\n')

    def test_overlapping_edit_blocks_local_sync_without_repeating_push(self):
        manifest = self.create()
        snapshot.prepare_checkout(self.repo, manifest)
        plan = snapshot.publication_plan(self.repo, manifest, {'one': 'Fix'}, self.base)
        attempt = Path(self.temp.name) / 'attempt.json'
        path = self.repo / 'file'
        path.write_text('different local edit\n')
        result = snapshot.publish_plan(self.repo, plan, attempt,
                                       runner=lambda args, **kwargs: subprocess.CompletedProcess(args, 0))
        self.assertEqual(result['state'], 'published')
        self.assertEqual(result['local_sync']['state'], 'blocked')
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), self.base)
        self.assertEqual(path.read_text(), 'different local edit\n')
        self.assertEqual(self.git('status', '--porcelain'), ' M file\n')

        path.write_text('changed\n')

        def remote_accepted(args, **kwargs):
            self.assertIn('ls-remote', args)
            return subprocess.CompletedProcess(args, 0, (plan['head'] + '\trefs/heads/main\n').encode(), b'')

        result = snapshot.reconcile_publication(self.repo, attempt, runner=remote_accepted)
        self.assertEqual(result['local_sync']['state'], 'synced')
        self.assertEqual(self.git('status', '--porcelain'), '')

    def test_local_sync_preserves_conflicting_staged_content_even_when_worktree_matches(self):
        manifest = self.create()
        snapshot.prepare_checkout(self.repo, manifest)
        plan = snapshot.publication_plan(self.repo, manifest, {'one': 'Fix'}, self.base)
        path = self.repo / 'file'
        path.write_text('staged only\n')
        self.git('add', 'file')
        path.write_text('changed\n')
        result = snapshot.publish_plan(self.repo, plan, Path(self.temp.name) / 'attempt.json',
                                       runner=lambda args, **kwargs: subprocess.CompletedProcess(args, 0))
        self.assertEqual(result['state'], 'published')
        self.assertEqual(result['local_sync']['state'], 'blocked')
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), self.base)
        self.assertEqual(self.git('show', ':file'), 'staged only\n')
        self.assertEqual(path.read_text(), 'changed\n')

    def test_publication_cas_rejection_needs_reconciliation(self):
        manifest_path = self.create()
        snapshot.prepare_checkout(self.repo, manifest_path)
        plan = snapshot.publication_plan(self.repo, manifest_path, {'one': 'Fix'}, self.base)
        attempt = Path(self.temp.name) / 'attempt.json'

        def rejected(args, **kwargs):
            self.assertIn('--force-with-lease=refs/heads/main:' + self.base, args)
            return subprocess.CompletedProcess(args, 1, b'', b'stale info')

        self.assertEqual(snapshot.publish_plan(self.repo, plan, attempt, runner=rejected)['state'], 'unknown')

        def remote_changed(args, **kwargs):
            return subprocess.CompletedProcess(args, 0, ('f' * 40 + '\trefs/heads/main\n').encode(), b'')

        self.assertEqual(snapshot.reconcile_publication(self.repo, attempt, runner=remote_changed)['state'], 'remote_changed')

    def test_patch_cannot_write_through_existing_symlink(self):
        (self.repo / 'link').symlink_to(Path(self.temp.name))
        self.git('add', 'link')
        self.git('commit', '-qm', 'existing link')
        self.base = self.git('rev-parse', 'HEAD').strip()
        patch = Path(self.temp.name) / 'escape.patch'
        patch.write_text('diff --git a/link/escape b/link/escape\nnew file mode 100644\n--- /dev/null\n+++ b/link/escape\n@@ -0,0 +1 @@\n+escape\n')
        with self.assertRaises(snapshot.SnapshotError):
            self.create([{'id': 'escape', 'patch': str(patch)}])
        self.assertFalse((Path(self.temp.name) / 'escape').exists())

    def test_bundle_digest_covers_resources_modes_and_escape(self):
        bundle = Path(self.temp.name) / 'Fixture.app'
        resources = bundle / 'Contents/Resources'
        resources.mkdir(parents=True)
        asset = resources / 'script.py'
        asset.write_text('original')
        original = snapshot.bundle_digest(bundle)
        asset.write_text('changed')
        self.assertNotEqual(original, snapshot.bundle_digest(bundle))
        original = snapshot.bundle_digest(bundle)
        asset.chmod(0o700)
        self.assertNotEqual(original, snapshot.bundle_digest(bundle))
        (resources / 'escape').symlink_to('/tmp')
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.bundle_digest(bundle)

    def test_build_info_requires_pinned_clean_commit(self):
        import json
        bundle = Path(self.temp.name) / 'Fixture.app'
        resources = bundle / 'Contents/Resources'
        resources.mkdir(parents=True)
        executable = bundle / 'Contents/MacOS/Switchboard'
        executable.parent.mkdir()
        executable.write_text('fixture')
        info = resources / 'build-info.json'
        info.write_text(json.dumps({'commit': self.base[:7], 'dirty': False}))
        snapshot.verify_build_info(bundle, {'commit': self.base})
        info.write_text(json.dumps({'commit': self.base[:7], 'dirty': True}))
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.verify_build_info(bundle, {'commit': self.base})
        info.write_text(json.dumps({'commit': 'f' * 7, 'dirty': False}))
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.verify_build_info(bundle, {'commit': self.base})

    def test_refuses_foreign_checkout(self):
        manifest = self.create()
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.prepare_checkout(self.repo, manifest, self.repo)

    def test_patch_checks_use_an_isolated_index(self):
        good, other = self.patch(), self.patch('other.patch', after='different')
        after_good = self.patch('after.patch', 'changed', 'finished')
        (self.repo / 'file').write_text('dirty\n')
        self.git('add', 'file')
        before = self.git('write-tree')
        self.assertTrue(snapshot.check_patch_applies_to_head(self.repo, self.base, good))
        self.assertFalse(snapshot.check_patch_applies_to_head(self.repo, self.base, after_good))
        self.assertEqual(snapshot.check_patches_compatible(self.repo, self.base, [good, other, after_good]), ([0, 2], [1]))
        self.assertEqual((self.git('write-tree'), (self.repo / 'file').read_text()), (before, 'dirty\n'))
        # An unknown head is an error, not a conflict of the task.
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.check_patch_applies_to_head(self.repo, 'f' * 40, good)

    def test_bisect_checkout_is_confined_and_leaves_nothing_behind(self):
        state = self.repo / '.build/verification'
        folder = state / 'batches/bisect-1/snapshot'
        manifest = snapshot.create_snapshot(self.repo, self.base, [], folder, allow_empty=True)
        self.assertEqual(manifest['tree'], self.git('rev-parse', self.base + '^{tree}').strip())
        for name in ('elsewhere', 'bisect-worktrees', 'bisect-worktrees/a/b', 'bisect-worktrees/../x', 'bisect-worktrees/.hidden'):
            for use in (lambda path: snapshot.prepare_checkout(self.repo, folder / 'manifest.json', path),
                        lambda path: snapshot.cleanup_bisect_checkout(self.repo, path)):
                with self.subTest(name=name), self.assertRaises(snapshot.SnapshotError):
                    use(state / name)
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.cleanup_bisect_checkout(self.repo, state / 'worktree')
        checkout = snapshot.prepare_checkout(self.repo, folder / 'manifest.json', state / 'bisect-worktrees/bisect-1')
        (checkout / 'build').mkdir()
        (checkout / 'build/output').write_text('left by a build')
        with self.assertRaises(snapshot.SnapshotError):
            snapshot.cleanup_bisect_checkout(self.repo, checkout, self.repo.parent)
        for _ in range(2):  # a second cleanup, for example after a crash, is harmless
            snapshot.cleanup_bisect_checkout(self.repo, checkout, folder.parent, manifest['digest'])
        self.assertFalse(checkout.exists() or folder.parent.exists())
        self.assertEqual(self.git('for-each-ref', 'refs/verification').strip(), '')
        self.assertNotIn('bisect-1', self.git('worktree', 'list'))


class ChangelogFoldingTests(SnapshotFixture):
    CHANGELOG = '# Changelog\n\n## [Unreleased]\n\n- Old.\n\n## [1.0.0] - 2026-01-01\n\n- First.\n'

    def setUp(self):
        super().setUp()
        (self.repo / 'CHANGELOG.md').write_text(self.CHANGELOG)
        self.git('add', 'CHANGELOG.md')
        self.git('commit', '-qm', 'changelog')
        self.base = self.git('rev-parse', 'HEAD').strip()
        # Fixed dates make the commit IDs of two equal plans equal.
        self.enterContext(patch.dict('os.environ', GIT_AUTHOR_DATE='2026-01-01T00:00:00Z', GIT_COMMITTER_DATE='2026-01-01T00:00:00Z'))

    def task(self, name, files, before=None, **extra):
        """A task whose patch turns the tree `before` into one with `files` (path: text; None deletes)."""
        import os
        before = before or self.base
        with tempfile.TemporaryDirectory() as folder:
            env = dict(os.environ, GIT_INDEX_FILE=folder + '/index')
            snapshot.git(self.repo, 'read-tree', before, env=env)
            entries = b''
            for index, (path, text) in enumerate(files.items()):
                mode, text = text if isinstance(text, tuple) else ('100644', text)
                if text is None:
                    blob = '0' * 40
                else:
                    blob_file = Path(folder) / f'blob-{index}'
                    blob_file.write_bytes(text.encode('utf-8'))
                    blob = snapshot.git(self.repo, 'hash-object', '-w', '--path', path, '--', str(blob_file)).decode().strip()
                entries += f'{"0" if text is None else mode} {blob}\t{path}\0'.encode()
            snapshot.git(self.repo, 'update-index', '-z', '--index-info', env=env, input=entries)
            tree = snapshot.git(self.repo, 'write-tree', env=env).decode().strip()
        path = Path(self.temp.name) / (name + '.patch')
        path.write_bytes(snapshot.git(self.repo, 'diff', '--binary', '--full-index', '--no-renames', before, tree))
        return dict(id=name, patch=str(path), **extra), tree

    def plan(self, *tasks):
        path = self.create([task for task, _ in tasks])
        snapshot.prepare_checkout(self.repo, path)
        manifest = json.loads(path.read_text())
        return manifest, snapshot.publication_plan(self.repo, path, {t['id']: 'Publish ' + t['id'] for t in manifest['tasks']}, self.base)

    def changed(self, before, after):
        return self.git('diff', '--name-only', before, after).split()

    def test_a_fragment_is_folded_and_removed(self):
        manifest, plan = self.plan(self.task('one', {'file': 'changed\n', 'changelog.d/e4-abc.md': '- New.\n- Old.\n'}))
        self.assertEqual(self.git('show', plan['head'] + ':CHANGELOG.md'), self.CHANGELOG.replace('- Old.', '- New.\n\n- Old.'))
        self.assertEqual(self.changed(manifest['tree'], plan['tree']), ['CHANGELOG.md', 'changelog.d/e4-abc.md'])
        self.assertEqual(self.changed(self.base, plan['head']), ['CHANGELOG.md', 'file'])
        self.assertEqual(plan['commits'], [{'id': 'one', 'commit': plan['head'], 'tree': plan['tree']}])
        self.assertEqual(self.git('rev-parse', plan['head'] + '^{tree}', plan['head'] + '^').split(), [plan['tree'], self.base])
        self.assertIn(plan['head'] + ':refs/heads/main', plan['push_arguments'])
        # A new plan of the same snapshot is the same commit.
        again = snapshot.publication_plan(self.repo, Path(self.temp.name) / 'snapshot/manifest.json', {'one': 'Publish one'}, self.base)
        self.assertEqual(again, plan)

    def test_fold_changelog_avoids_hash_object_stdin_and_cleans_up_tempfile(self):
        real_git = snapshot.git
        hash_calls = []
        task = self.task('one', {'file': 'changed\n', 'changelog.d/e4-abc.md': '- New.\n'})

        def recording_git(repo, *args, **kwargs):
            if args and args[0] == 'hash-object':
                hash_calls.append(args)
                self.assertNotIn('--stdin', args)
                self.assertNotIn('--stdin-paths', args)
                self.assertIn('--path', args)
                self.assertEqual(args[args.index('--path') + 1], 'CHANGELOG.md')
                self.assertTrue(Path(args[-1]).is_file())
            return real_git(repo, *args, **kwargs)

        with patch.object(snapshot, 'git', side_effect=recording_git):
            _, plan = self.plan(task)

        self.assertGreaterEqual(len(hash_calls), 1)
        for args in hash_calls:
            self.assertFalse(Path(args[-1]).exists())
        self.assertEqual(self.git('show', plan['head'] + ':CHANGELOG.md'), self.CHANGELOG.replace('- Old.', '- New.\n\n- Old.'))

    def test_every_commit_of_a_batch_is_folded(self):
        manifest, plan = self.plan(self.task('one', {'changelog.d/zz.md': '- Z.\n'}), self.task('two', {'file': 'changed\n'}),
                                   self.task('three', {'changelog.d/aa.md': '- A.\n'}))
        first, second, third = (c['commit'] for c in plan['commits'])
        self.assertEqual(self.git('rev-list', '--reverse', self.base + '..' + plan['head']).split(), [first, second, third])
        self.assertEqual([self.changed(*pair) for pair in ((self.base, first), (first, second), (second, third))], [['CHANGELOG.md'], ['file'], ['CHANGELOG.md']])
        self.assertIn('\n\n- A.\n\n- Z.\n\n- Old.\n', self.git('show', third + ':CHANGELOG.md'))
        self.assertEqual(self.changed(manifest['tree'], plan['tree']), ['CHANGELOG.md', 'changelog.d/aa.md', 'changelog.d/zz.md'])

    def test_a_dependent_task_may_change_or_drop_a_fragment(self):
        one = self.task('one', {'changelog.d/aa.md': '- A.\n', 'changelog.d/bb.md': '- B.\n'})
        two = self.task('two', {'changelog.d/aa.md': None, 'changelog.d/bb.md': '- Better B.\n'}, before=one[1], dependencies=['one'])
        _, plan = self.plan(one, two)
        self.assertEqual(self.git('show', plan['head'] + ':CHANGELOG.md'), self.CHANGELOG.replace('- Old.', '- Better B.\n\n- Old.'))
        self.assertNotIn('changelog.d', self.git('ls-tree', '-r', '--name-only', plan['head']))

    def test_a_fragment_task_and_a_direct_edit_of_another_task_combine(self):
        _, plan = self.plan(self.task('one', {'CHANGELOG.md': self.CHANGELOG.replace('- Old.', '- Direct.\n\n- Old.')}), self.task('two', {'changelog.d/aa.md': '- A.\n'}))
        self.assertIn('- A.\n\n- Direct.\n\n- Old.\n', self.git('show', plan['head'] + ':CHANGELOG.md'))

    def test_without_fragments_the_plan_is_byte_identical(self):
        # A fragment that is already on main belongs to no task, so it changes nothing either.
        self.git('update-index', '--add', '--cacheinfo', '100644', self.git('rev-parse', 'HEAD:file').strip(), 'changelog.d/Stray.md')
        self.git('commit', '-qm', 'stray')
        self.base = self.git('rev-parse', 'HEAD').strip()
        manifest, plan = self.plan(self.task('one', {'file': 'changed\n'}), self.task('two', {'CHANGELOG.md': self.CHANGELOG + '\n'}))
        parent = self.base
        for task, commit in zip(manifest['tasks'], plan['commits'], strict=True):
            parent = snapshot.git(self.repo, 'commit-tree', task['tree'], '-p', parent, input=f'Publish {task["id"]}\n'.encode()).decode().strip()
            self.assertEqual(commit, {'id': task['id'], 'commit': parent, 'tree': task['tree']})
        self.assertEqual((plan['head'], plan['tree']), (parent, manifest['tree']))
        self.assertEqual(set(plan), {'snapshot_digest', 'expected_remote_base', 'target_ref', 'commits', 'head', 'tree', 'push_arguments'})

    def test_bad_fragments_never_become_a_snapshot(self):
        edited = self.CHANGELOG + '\n- Edit.\n'
        for name, files in {'mixed': {'CHANGELOG.md': edited, 'changelog.d/ab.md': '- A.\n'}, 'header': {'changelog.d/ab.md': '## [2.0.0]\n'},
                            'large': {'changelog.d/ab.md': '- ' + 'x' * 2047}, 'folder': {'changelog.d/sub/ab.md': '- A.\n'}, 'slug': {'changelog.d/AB.md': '- A.\n'},
                            'link': {'changelog.d/ab.md': ('120000', '- A.')}, 'linked-folder': {'changelog.d': ('120000', 'file')},
                            'broken': {'CHANGELOG.md': None, 'changelog.d/ab.md': '- A.\n'}}.items():
            with self.subTest(name=name), self.assertRaises(snapshot.SnapshotError):
                self.create([self.task(name, files)[0]])
            self.assertFalse((Path(self.temp.name) / 'snapshot').exists())

    def test_a_batch_without_an_unreleased_section_is_refused(self):
        with self.assertRaisesRegex(snapshot.SnapshotError, 'Cannot fold'):
            self.create([self.task('one', {'CHANGELOG.md': '# Changelog\n'})[0], self.task('two', {'changelog.d/ab.md': '- A.\n'})[0]])

    def test_a_crash_during_the_push_resumes_with_the_folded_commit(self):
        _, plan = self.plan(self.task('one', {'file': 'changed\n', 'changelog.d/ab.md': '- A.\n'}))
        attempt = Path(self.temp.name) / 'publication-attempt.json'

        def crash(args, **kwargs):
            self.assertIn(plan['head'] + ':refs/heads/main', args)
            recorded = json.loads(attempt.read_text())
            self.assertEqual((recorded['state'], recorded['plan']['head'], recorded['plan']['tree']), ('unknown', plan['head'], plan['tree']))
            raise KeyboardInterrupt

        with self.assertRaises(KeyboardInterrupt):
            snapshot.publish_plan(self.repo, plan, attempt, runner=crash)
        result = snapshot.reconcile_publication(self.repo, attempt, runner=lambda args, **kwargs: subprocess.CompletedProcess(
            args, 0, (plan['head'] + '\trefs/heads/main\n').encode(), b''))
        self.assertEqual((result['state'], result['local_sync']['state']), ('published', 'synced'))
        self.assertEqual((self.git('rev-parse', 'HEAD').strip(), self.git('status', '--porcelain')), (plan['head'], ''))
        self.assertIn('- A.', (self.repo / 'CHANGELOG.md').read_text())

    def test_a_checkout_that_still_has_the_fragment_keeps_its_files(self):
        _, plan = self.plan(self.task('one', {'file': 'changed\n', 'changelog.d/ab.md': '- A.\n'}))
        (self.repo / 'file').write_text('changed\n')
        (self.repo / 'changelog.d').mkdir()
        (self.repo / 'changelog.d/ab.md').write_text('- A.\n')
        result = snapshot.publish_plan(self.repo, plan, Path(self.temp.name) / 'attempt.json', runner=lambda args, **kwargs: subprocess.CompletedProcess(args, 0))
        self.assertEqual((result['state'], result['local_sync']['state']), ('published', 'blocked'))
        self.assertEqual(self.git('status', '--porcelain', '-uall'), ' M file\n?? changelog.d/ab.md\n')

    def test_blocked_local_sync_diagnoses_orphaned_changelog_and_safe_sync_recovers(self):
        # Simulate an archived chat leaving an uncommitted CHANGELOG.md edit in the main checkout,
        # while two subsequent tasks publish via changelog.d fragments.
        _, plan1 = self.plan(self.task('one', {'file': 'v1\n', 'changelog.d/e4-one.md': '- One.\n'}))
        (self.repo / 'CHANGELOG.md').write_text(self.CHANGELOG.replace('- Old.', '- Archived chat edit.\n\n- Old.'))
        (self.repo / 'file').write_text('v1\n')
        (self.repo / 'changelog.d').mkdir()
        (self.repo / 'changelog.d/e4-one.md').write_text('- One.\n')
        (self.repo / 'unrelated.txt').write_text('keep me\n')
        (self.repo / 'staged.txt').write_text('staged unrelated\n')
        self.git('add', 'staged.txt')

        res1 = snapshot.publish_plan(self.repo, plan1, Path(self.temp.name) / 'attempt1.json',
                                     runner=lambda args, **kwargs: subprocess.CompletedProcess(args, 0))
        self.assertEqual(res1['state'], 'published')
        self.assertEqual(res1['local_sync']['state'], 'blocked')
        self.assertEqual(res1['local_sync']['behind_commits'], 1)
        self.assertEqual(res1['local_sync']['conflicting_files'], ['CHANGELOG.md'])
        self.assertEqual(res1['local_sync']['already_published_files'], ['file'])
        self.assertEqual(res1['local_sync']['stale_changelog_fragments'], ['changelog.d/e4-one.md'])

        # Second publish built on plan1['head'] while local main is still at self.base.
        t2_manifest = Path(self.temp.name) / 'm2'
        patch2 = Path(self.temp.name) / 'p2.patch'
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, GIT_INDEX_FILE=str(Path(tmp) / 'index'))
            snapshot.git(self.repo, 'read-tree', plan1['head'], env=env)
            blob = snapshot.git(self.repo, 'hash-object', '-w', '--stdin', input=b'v2\n').decode().strip()
            frag = snapshot.git(self.repo, 'hash-object', '-w', '--stdin', input=b'- Two.\n').decode().strip()
            snapshot.git(self.repo, 'update-index', '--add', '--cacheinfo', '100644', blob, 'file', env=env)
            snapshot.git(self.repo, 'update-index', '--add', '--cacheinfo', '100644', frag, 'changelog.d/e4-two.md', env=env)
            patch2.write_bytes(snapshot.git(self.repo, 'diff', '--cached', '--binary', plan1['head'], env=env))
        snapshot.create_snapshot(self.repo, plan1['head'], [{'id': 'two', 'patch': str(patch2)}], t2_manifest)
        snapshot.prepare_checkout(self.repo, t2_manifest / 'manifest.json')
        plan2 = snapshot.publication_plan(self.repo, t2_manifest / 'manifest.json', {'two': 'Second'}, plan1['head'])
        (self.repo / 'file').write_text('v2\n')
        (self.repo / 'changelog.d/e4-two.md').write_text('- Two.\n')

        res2 = snapshot.publish_plan(self.repo, plan2, Path(self.temp.name) / 'attempt2.json',
                                     runner=lambda args, **kwargs: subprocess.CompletedProcess(args, 0))
        self.assertEqual(res2['state'], 'published')
        self.assertEqual(res2['local_sync']['state'], 'blocked')
        self.assertIn('2 commit(s) behind', res2['local_sync']['reason'])
        self.assertEqual(res2['local_sync']['behind_commits'], 2)
        self.assertEqual(res2['local_sync']['conflicting_files'], ['CHANGELOG.md'])
        self.assertEqual(res2['local_sync']['already_published_files'], ['file'])
        self.assertEqual(res2['local_sync']['stale_changelog_fragments'], ['changelog.d/e4-one.md', 'changelog.d/e4-two.md'])

        # sync_local_branch_safe refuses while CHANGELOG.md still has the orphaned edit.
        blocked = snapshot.sync_local_branch_safe(self.repo, target_ref=plan2['head'], branch='main')
        self.assertEqual(blocked['state'], 'blocked')
        self.assertEqual(blocked['conflicting_files'], ['CHANGELOG.md'])
        self.assertIn('CHANGELOG.md', blocked['reason'])
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), self.base)

        # Once the orphaned CHANGELOG.md edit is restored to base, dry-run reports would_sync and sync-local fast-forwards safely.
        (self.repo / 'CHANGELOG.md').write_text(self.CHANGELOG)
        dry = snapshot.sync_local_branch_safe(self.repo, target_ref=plan2['head'], branch='main', dry_run=True)
        self.assertEqual(dry['state'], 'would_sync')
        self.assertEqual(dry['already_published_files'], ['file'])
        self.assertEqual(dry['clean_to_update_files'], ['CHANGELOG.md'])
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), self.base)

        synced = snapshot.sync_local_branch_safe(self.repo, target_ref=plan2['head'], branch='main', prune_stale_fragments=True)
        self.assertEqual(synced['state'], 'synced')
        self.assertEqual(synced['head'], plan2['head'])
        self.assertEqual(synced['fast_forwarded_commits'], 2)
        self.assertEqual(synced['pruned_fragments'], ['changelog.d/e4-one.md', 'changelog.d/e4-two.md'])
        self.assertEqual(self.git('rev-parse', 'HEAD').strip(), plan2['head'])
        self.assertIn('- One.', (self.repo / 'CHANGELOG.md').read_text())
        self.assertIn('- Two.', (self.repo / 'CHANGELOG.md').read_text())
        self.assertEqual((self.repo / 'unrelated.txt').read_text(), 'keep me\n')
        self.assertEqual(self.git('show', ':staged.txt'), 'staged unrelated\n')
        self.assertEqual(self.git('status', '--porcelain', '-uall'), 'A  staged.txt\n?? unrelated.txt\n')


if __name__ == '__main__':
    unittest.main()
