"""Changelog rotation checks; pure text, no git or files outside a temporary directory."""
import datetime
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location('changelog', Path(__file__).with_name('changelog.py'))
changelog = importlib.util.module_from_spec(spec)
spec.loader.exec_module(changelog)

SAMPLE = """# Changelog

Intro paragraph with a [link](https://example.com) that must stay.

## [Unreleased]

### Fixed

- A fix.

## [1.0.0] - 2026-10-31

First release.

[Unreleased]: https://github.com/DPostnik/Switchboard/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/DPostnik/Switchboard/releases/tag/v1.0.0
"""


class ChangelogTests(unittest.TestCase):
    def test_rotate_moves_unreleased_into_the_new_version_and_updates_links(self):
        result = changelog.rotate(SAMPLE, '1.1.0', today=datetime.date(2026, 11, 5))
        self.assertEqual(result, """# Changelog

Intro paragraph with a [link](https://example.com) that must stay.

## [Unreleased]

## [1.1.0] - 2026-11-05

### Fixed

- A fix.

## [1.0.0] - 2026-10-31

First release.

[Unreleased]: https://github.com/DPostnik/Switchboard/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/DPostnik/Switchboard/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/DPostnik/Switchboard/releases/tag/v1.0.0
""")
        self.assertEqual(changelog.unreleased(result), '')
        self.assertEqual(changelog.unreleased(SAMPLE), '### Fixed\n\n- A fix.')

    def test_first_release_links_to_the_tag(self):
        text = "# Changelog\n\n## [Unreleased]\n\n- Everything.\n"
        result = changelog.rotate(text, '1.0.0', today=datetime.date(2026, 10, 31))
        self.assertIn('## [1.0.0] - 2026-10-31\n\n- Everything.\n', result)
        self.assertTrue(result.endswith('[1.0.0]: https://github.com/DPostnik/Switchboard/releases/tag/v1.0.0\n'))

    def test_refuses_empty_unreleased_bad_versions_and_duplicates(self):
        rotated = changelog.rotate(SAMPLE, '1.1.0', today=datetime.date(2026, 11, 5))
        with self.assertRaises(changelog.ChangelogError):
            changelog.rotate(rotated, '1.2.0')
        with self.assertRaises(changelog.ChangelogError):
            changelog.rotate(SAMPLE, '1.0.0')
        with self.assertRaises(changelog.ChangelogError):
            changelog.rotate(SAMPLE, 'v1.1')
        with self.assertRaises(changelog.ChangelogError):
            changelog.rotate("# No sections\n", '1.1.0')

    def test_cli_print_does_not_write(self):
        import tempfile
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'CHANGELOG.md'
            path.write_text(SAMPLE)
            self.assertEqual(changelog.main(['rotate', '1.1.0', '--path', str(path), '--print']), 0)
            self.assertEqual(path.read_text(), SAMPLE)
            self.assertEqual(changelog.main(['rotate', '1.1.0', '--path', str(path)]), 0)
            self.assertIn('## [1.1.0] - ', path.read_text())
            self.assertEqual(changelog.main(['unreleased', '--path', str(path)]), 1)

    # Fragments

    def test_parse_fragment_accepts_one_to_five_bullets(self):
        for path in ('changelog.d/e4-1a2b3c4d.md', 'changelog.d/fix_a.b-2.md', 'changelog.d/' + 'a' * 81 + '.md'):
            self.assertEqual(changelog.parse_fragment(path, '- Один.  \n- Two.\n'.encode()), ['- Один.', '- Two.'])
        self.assertEqual(len(changelog.parse_fragment('changelog.d/ab.md', b'- x\n' * 5)), 5)
        self.assertEqual(changelog.parse_fragment('changelog.d/ab.md', b'- ' + b'x' * 2046), ['- ' + 'x' * 2046])

    def test_parse_fragment_refuses_bad_names_modes_and_content(self):
        good = b'- Fine.\n'
        for path in ('changelog.d/a.md', 'changelog.d/Upper.md', 'changelog.d/.hidden.md', 'changelog.d/sub/ab.md', 'changelog.d/ab.txt', 'changelog.d',
                     'changelog.d/' + 'a' * 82 + '.md', 'changelog.d/ab.md\n', 'changelog.d/a b.md', 'other/ab.md', '../changelog.d/ab.md'):
            with self.subTest(path=path), self.assertRaises(changelog.ChangelogError):
                changelog.parse_fragment(path, good)
        for mode in ('120000', '160000', '040000'):
            with self.subTest(mode=mode), self.assertRaises(changelog.ChangelogError):
                changelog.parse_fragment('changelog.d/ab.md', good, mode)
        for data in (b'', b'\n', b'- x\n' * 6, b'- ' + b'x' * 2047, b'- \xff\n', b'plain\n', b'- a\n\n- b\n', b'- \n', b'* a\n', b'\xef\xbb\xbf- a\n',
                     b'## [1.0.0] - 2026-01-01\n', b'- ## [1.0.0]\n', b'- a\r## [1.0.0]\n', '- a\u2028## [1.0.0]\n'.encode()):
            with self.subTest(data=data[:20]), self.assertRaises(changelog.ChangelogError):
                changelog.parse_fragment('changelog.d/ab.md', data)

    def test_merge_sorts_by_name_and_is_idempotent(self):
        fragments = {'changelog.d/zz.md': b'- Last.\n- A fix.\n', 'changelog.d/aa.md': b'- First.\n- Second.\n', 'changelog.d/bb.md': b'- First.\n'}
        merged = changelog.merge_fragments(SAMPLE, fragments)
        self.assertEqual(merged, SAMPLE.replace('## [Unreleased]\n\n', '## [Unreleased]\n\n- First.\n\n- Second.\n\n- Last.\n\n', 1))
        self.assertEqual(changelog.merge_fragments(merged, fragments), merged)
        self.assertEqual(changelog.merge_fragments(SAMPLE, {}), SAMPLE)

    def test_merge_into_an_empty_section(self):
        fragment = {'changelog.d/ab.md': b'- New.'}
        self.assertEqual(changelog.merge_fragments('# C\n\n## [Unreleased]\n', fragment), '# C\n\n## [Unreleased]\n\n- New.\n')
        # A released bullet with the same text does not count as a duplicate.
        self.assertEqual(changelog.merge_fragments('## [Unreleased]\n\n## [1.0.0] - 2026-01-01\n\n- New.\n', fragment),
                         '## [Unreleased]\n\n- New.\n\n## [1.0.0] - 2026-01-01\n\n- New.\n')
        for text in ('# C\n', '## [1.0.0] - 2026-01-01\n\n- Old.\n'):
            with self.assertRaises(changelog.ChangelogError):
                changelog.merge_fragments(text, fragment)

    def test_rotate_refuses_unfolded_fragments(self):
        import tempfile
        with self.assertRaisesRegex(changelog.ChangelogError, 'changelog.d/ab.md'):
            changelog.rotate(SAMPLE, '1.1.0', stray=['changelog.d/ab.md'])
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'CHANGELOG.md'
            path.write_text(SAMPLE)
            fragment = path.parent / 'changelog.d/ab.md'
            fragment.parent.mkdir()
            fragment.write_text('- New.\n')
            for extra in ([], ['--print']):
                self.assertEqual(changelog.main(['rotate', '1.1.0', '--path', str(path), *extra]), 1)
            self.assertEqual(path.read_text(), SAMPLE)
            fragment.unlink()
            self.assertEqual(changelog.main(['rotate', '1.1.0', '--path', str(path)]), 0)


if __name__ == '__main__':
    unittest.main()
