#!/usr/bin/env python3
"""Unit tests for scripts/lint-swift.py and .swiftlint.yml."""
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent


def load_module():
    spec = importlib.util.spec_from_file_location('lint_swift', ROOT / 'scripts/lint-swift.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


lint_swift = load_module()


class LintSwiftTests(unittest.TestCase):
    def test_swiftlint_config_exists_and_is_warning_only(self):
        cfg = (ROOT / '.swiftlint.yml').read_text(encoding='utf-8')
        self.assertIn('only_rules:', cfg)
        for rule in ('force_cast', 'force_try', 'force_unwrapping', 'file_length', 'function_body_length'):
            self.assertIn(rule, cfg)
        for custom in ('empty_catch:', 'avoid_async_after:', 'ui_task_sleep:'):
            self.assertIn(custom, cfg)

    def test_fallback_detects_bug_prone_patterns_and_ignores_comments(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ui_file = root / 'Sources/AppUI/SampleView.swift'
            ui_file.parent.mkdir(parents=True)
            ui_file.write_text(
                '// try! as! asyncAfter( Task.sleep catch {}\n'
                'let a = try! foo()\n'
                'let b = x as! Int\n'
                'DispatchQueue.main.asyncAfter(deadline: .now()) {}\n'
                'try? await Task.sleep(for: .milliseconds(50))\n'
                'do { try work() } catch {}\n',
                encoding='utf-8',
            )
            warnings = lint_swift.lint_swift_fallback(['Sources/AppUI/SampleView.swift'], root=root)
            joined = '\n'.join(warnings)
            self.assertEqual(len(warnings), 5, joined)
            for tag in ('[force_try]', '[force_cast]', '[avoid_async_after]', '[ui_task_sleep]', '[empty_catch]'):
                self.assertIn(tag, joined)

    def test_ui_task_sleep_is_scoped_to_appui(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            core_file = root / 'Sources/AppCore/Worker.swift'
            core_file.parent.mkdir(parents=True)
            core_file.write_text('try? await Task.sleep(for: .seconds(1))\n', encoding='utf-8')
            warnings = lint_swift.lint_swift_fallback(['Sources/AppCore/Worker.swift'], root=root)
            self.assertEqual(warnings, [])

    def test_file_length_warning_triggers_above_threshold(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            big = root / 'Sources/AppCore/Big.swift'
            big.parent.mkdir(parents=True)
            big.write_text('let x = 1\n' * 1005, encoding='utf-8')
            warnings = lint_swift.lint_swift_fallback(['Sources/AppCore/Big.swift'], root=root)
            self.assertEqual(len(warnings), 1)
            self.assertIn('[file_length]', warnings[0])

    def test_cli_exits_zero_without_strict(self):
        res = subprocess.run(
            [sys.executable, '-B', str(ROOT / 'scripts/lint-swift.py'), '--no-static', '--paths', 'Sources/AppCore/AppRestart.swift'],
            capture_output=True, text=True, cwd=ROOT,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn('lint-swift:', res.stdout)


if __name__ == '__main__':
    unittest.main()
