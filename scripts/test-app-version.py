"""App version checks in temporary git repositories."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
ENV = {key: value for key, value in os.environ.items() if not key.startswith('GIT_')}
ENV.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull,
           GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='test@example.com',
           GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='test@example.com')


class AppVersionTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.repo = self.root / 'repo'
        self.repo.mkdir()
        self.git('init', '-q', '-b', 'main')
        self.commit('Sources/a.swift')
        self.release('1.2.0')

    def git(self, *args):
        result = subprocess.run(['git', *args], cwd=self.repo, env=ENV, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def commit(self, path, text=None):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text if text is not None else (file.read_text() if file.exists() else '') + 'x\n')
        self.git('add', path)
        self.git('commit', '-q', '-m', path)

    def release(self, version):
        self.commit('VERSION', version + '\n')

    def run_script(self, *args, repo=None):
        return subprocess.run([sys.executable, '-B', str(SCRIPTS / 'app-version.py'), '--repo', str(repo or self.repo), *args],
                              env=ENV, capture_output=True, text=True)

    def version(self, *args, repo=None):
        result = self.run_script(*args, repo=repo)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def test_every_commit_adds_one_patch(self):
        self.assertEqual(self.version(), '1.2.0')
        for number, path in enumerate(('Sources/a.swift', 'README.md', 'Tests/a.swift'), 1):
            self.commit(path)
            self.assertEqual(self.version(), f'1.2.{number}')
        self.assertEqual(self.version('--ref', 'HEAD~1'), '1.2.2')

    def test_tag_wins_over_the_version_commit_only_when_it_is_an_ancestor(self):
        self.commit('a')
        self.git('tag', '-a', 'v1.2.0', '-m', 'release')
        self.commit('b')
        self.assertEqual(self.version(), '1.2.1')
        self.git('switch', '-q', '--orphan', 'elsewhere')
        self.commit('c')
        self.git('tag', '-f', 'v1.2.0')
        self.git('switch', '-q', 'main')
        self.assertEqual(self.version(), '1.2.2')

    def test_new_release_resets_the_patch_before_its_tag_exists(self):
        self.git('tag', 'v1.2.0')
        self.commit('a')
        self.release('2.0.0')
        self.assertEqual(self.version(), '2.0.0')
        self.commit('b')
        self.assertEqual(self.version(), '2.0.1')
        self.git('tag', 'v2.0.0', 'HEAD~1')
        self.commit('c')
        self.assertEqual(self.version(), '2.0.2')
        self.assertEqual(self.version('--ref', 'HEAD~3'), '1.2.1')

    def test_patch_release_continues_from_its_own_patch(self):
        self.release('1.2.7')
        self.commit('a')
        self.assertEqual(self.version(), '1.2.8')

    def test_branch_rebase_squash_and_merge(self):
        self.git('switch', '-q', '-c', 'topic')
        self.commit('b')
        self.commit('c')
        self.assertEqual(self.version(), '1.2.2')
        self.git('switch', '-q', 'main')
        self.commit('a')
        self.git('switch', '-q', 'topic')
        self.git('rebase', '-q', 'main')
        self.assertEqual(self.version(), '1.2.3')
        self.git('switch', '-q', 'main')
        self.git('branch', 'merged')
        self.git('merge', '-q', '--squash', 'topic')
        self.git('commit', '-q', '-m', 'squash')
        self.assertEqual(self.version(), '1.2.2')
        self.git('switch', '-q', 'merged')
        self.git('merge', '-q', '--no-ff', '-m', 'merge', 'topic')
        self.assertEqual(self.version(), '1.2.2')

    def test_uncommitted_version_is_a_new_base(self):
        self.commit('a')
        (self.repo / 'VERSION').write_text('1.3.0\n')
        self.assertEqual(self.version(), '1.3.0')
        self.assertEqual(self.version('--ref', 'main'), '1.2.1')
        self.git('rm', '-q', '--cached', 'VERSION')
        self.git('commit', '-q', '-m', 'untrack')
        self.assertEqual(self.version(), '1.3.0')

    def test_shallow_clone(self):
        self.commit('a')
        self.commit('b')
        self.commit('c')

        def clone(depth):
            target = self.root / f'depth-{depth}'
            self.git('clone', '-q', '--no-tags', '--depth', str(depth), self.repo.as_uri(), str(target))
            return target

        for depth in (1, 2):
            short = clone(depth)
            result = self.run_script(repo=short)
            self.assertEqual(result.returncode, 1, f'depth={depth}')
            self.assertEqual(result.stdout, '')
            self.assertIn('git fetch --unshallow --tags', result.stderr)
            fallback = json.loads(self.version('--json', '--allow-shallow-fallback', repo=short))
            self.assertEqual((fallback['version'], fallback['shallowFallback']), ('1.2.0', True))

        self.commit('d')
        self.release('1.3.0')
        self.git('tag', 'v1.3.0')
        tagged_depth1 = self.root / 'depth-1-tagged'
        self.git('clone', '-q', '--depth', '1', self.repo.as_uri(), str(tagged_depth1))
        self.assertEqual(self.version(repo=tagged_depth1), '1.3.0')
        self.commit('e')
        # The release commit has its parent in the clone, so the count is exact.
        self.assertEqual(self.version(repo=clone(3)), '1.3.1')

    def test_json(self):
        base = self.git('rev-parse', 'HEAD')
        self.commit('a')
        self.assertEqual(json.loads(self.version('--json')), {
            'version': '1.2.1', 'baseVersion': '1.2.0', 'baseCommit': base, 'commit': self.git('rev-parse', 'HEAD'),
            'commitsSinceBase': 1, 'shallowFallback': False})

    def test_refuses_bad_input(self):
        self.assertEqual(self.run_script('--ref', 'missing').returncode, 1)
        (self.repo / 'VERSION').write_text('next\n')
        self.assertEqual(self.run_script().returncode, 1)

    @unittest.skipUnless(shutil.which('zsh'), 'release.sh needs zsh')
    def test_release_never_goes_backwards(self):
        for name in ('app-version.py', 'changelog.py', 'release.sh'):
            self.commit(f'scripts/{name}', (SCRIPTS / name).read_text())
        self.commit('CHANGELOG.md', '# Changelog\n\n## [Unreleased]\n\n- Change.\n')
        self.assertEqual(self.version(), '1.2.4')

        def release(version):
            return subprocess.run(['zsh', 'scripts/release.sh', version, '--dry-run'], cwd=self.repo,
                                  env={**ENV, 'PYTHONDONTWRITEBYTECODE': '1'}, capture_output=True, text=True)

        for version in ('1.1.9', '1.2.0', '1.2.3', '1.2.4'):
            result = release(version)
            self.assertEqual(result.returncode, 1, version)
            self.assertIn('1.2.4', result.stderr)
        for version in ('1.2.5', '1.3.0', '2.0.0'):
            result = release(version)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
