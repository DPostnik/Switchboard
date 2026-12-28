"""Decision checks for compat-check.py; pure, no processes, network or files outside the repository sources."""
import datetime
import runpy
import tempfile
import json
import importlib.util
import unittest
from unittest import mock
from pathlib import Path

spec = importlib.util.spec_from_file_location('compat_check', Path(__file__).with_name('compat-check.py'))
compat = importlib.util.module_from_spec(spec)
spec.loader.exec_module(compat)

NOW = datetime.datetime(2026, 11, 2, 3, 40, tzinfo=datetime.timezone.utc)
VERIFIED = {'codex': ['0.160.0'], 'claude': ['2.1.292'], 'antigravity': ['1.6.2']}


class CompatCheckTests(unittest.TestCase):
    def test_candidate_must_pass_every_live_scenario_on_its_first_run(self):
        trial = runpy.run_path(str(Path(__file__).with_name('codex-candidate.py')))
        required, passed = trial['REQUIRED'], trial['passed']
        rows = [f'✔ Test {name}() passed after 0.6 seconds.' for name in required]
        self.assertTrue(passed('\n'.join(rows), 0))
        self.assertFalse(passed('\n'.join(rows[:-1]), 0))
        self.assertFalse(passed('\n'.join(rows + ['FLAKY']), 0))
        self.assertFalse(passed('\n'.join(rows), 1))

    def test_receipt_is_bound_to_the_selected_binary_and_reported_version(self):
        trial = runpy.run_path(str(Path(__file__).with_name('codex-candidate.py')))
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            install = root / 'tested'
            install.mkdir()
            (root / 'bin').symlink_to(install)
            exe = install / 'codex'
            exe.write_bytes(b'original')
            (install / trial['RECEIPT']).write_text(json.dumps(dict(version='1.2.3', sha256=trial['sha'](exe))))
            self.assertTrue(trial['verified_active'](root, '1.2.3'))
            self.assertFalse(trial['verified_active'](root, '1.2.4'))
            exe.write_bytes(b'replaced')
            self.assertFalse(trial['verified_active'](root, '1.2.3'))

    def test_restart_request_is_one_attempt_and_reports_outcome(self):
        with tempfile.TemporaryDirectory() as root:
            calls = Path(root) / 'calls'
            app = Path(root) / 'Switchboard'
            (Path(root) / 'Switchboard.fixture').write_text(f'#!/bin/sh\necho "$@" >> \'{calls}\'\nexit ${{CODE:-0}}\n')
            app.symlink_to(compat.ROOT / 'Tests/Fixtures/fixture-launcher')
            self.assertEqual(compat.request_restart(str(app)), 'restart requested')
            self.assertEqual(calls.read_text(), '--request-restart\n')
            self.assertEqual(compat.request_restart(str(Path(root) / 'missing')), 'restart not requested: app not found')

    def test_policy_matches_the_app(self):
        self.assertEqual(compat.classify('0.160.0', VERIFIED['codex']), 'verified')
        self.assertEqual(compat.classify('0.160.4', VERIFIED['codex']), 'same-minor')
        self.assertEqual(compat.classify('0.159.2', VERIFIED['codex']), 'unsupported')
        self.assertEqual(compat.classify('0.158.1', VERIFIED['codex']), 'unsupported')
        self.assertEqual(compat.classify('0.161.0', VERIFIED['codex']), 'unsupported')
        self.assertEqual(compat.classify('0.160.00', VERIFIED['codex']), 'unsupported')
        self.assertEqual(compat.classify('2.1.316', VERIFIED['claude']), 'same-minor')
        self.assertEqual(compat.classify('2.2.0', VERIFIED['claude']), 'unsupported')
        self.assertEqual(compat.classify(None, VERIFIED['claude']), 'missing')

    def test_verified_versions_are_read_from_the_sources(self):
        verified = compat.verified_versions(compat.ROOT)
        self.assertEqual(verified['codex'], ['0.160.0'])
        self.assertEqual(len(verified['claude']), 1)
        self.assertEqual(verified['antigravity'], ['1.5.26', '1.6.2'])

    def test_antigravity_live_check_skips_cleanly_when_binary_is_absent(self):
        self.assertEqual(compat.AGENTS['antigravity']['version'].match('1.6.2')[1], '1.6.2')
        with mock.patch.object(compat, 'executable', return_value=None), \
             mock.patch.object(compat.subprocess, 'run') as run:
            self.assertIsNone(compat.run_live('antigravity', compat.ROOT))
            run.assert_not_called()
            versions, latest = {'antigravity': '1.6.3'}, {'antigravity': '1.7.0'}
            line, findings, state = compat.evaluate({}, VERIFIED, versions, latest, lambda a, v: compat.run_live(a, compat.ROOT), NOW)
        self.assertIn('antigravity 1.6.3 same-minor, live tests not run, latest 1.7.0 (unsupported)', line)
        self.assertEqual(state['checked'].get('antigravity', {}), {})
        self.assertEqual([k for k, _ in findings], ['antigravity:published:1.7'])

    def test_antigravity_live_check_runs_handshake_test_when_binary_is_present(self):
        with mock.patch.object(compat, 'executable', return_value='/tmp/fake-antigravity'), \
             mock.patch.object(compat.subprocess, 'run', return_value=mock.Mock(returncode=0)) as run:
            self.assertEqual(compat.run_live('antigravity', compat.ROOT), 'passed')
            run.assert_called_once()
            cmd, kwargs = run.call_args[0][0], run.call_args[1]
            self.assertEqual(cmd, ['zsh', 'scripts/test.sh', '--filter', 'AntigravityCompatibilityTests'])
            self.assertEqual(kwargs['env']['SWITCHBOARD_ANTIGRAVITY_COMPATIBILITY_LIVE'], '1')
            self.assertEqual(kwargs['env']['SWITCHBOARD_ANTIGRAVITY_EXECUTABLE'], '/tmp/fake-antigravity')
        with mock.patch.object(compat, 'executable', return_value='/tmp/fake-antigravity'), \
             mock.patch.object(compat.subprocess, 'run', return_value=mock.Mock(returncode=1)):
            self.assertEqual(compat.run_live('antigravity', compat.ROOT), 'failed')
        line, findings, state = compat.evaluate({}, VERIFIED, {'antigravity': '1.6.3'}, {}, lambda a, v: 'passed', NOW)
        self.assertTrue(line.startswith('ok '), line)
        self.assertIn('antigravity 1.6.3 same-minor, live tests passed', line)
        self.assertEqual(state['checked']['antigravity']['1.6.3']['result'], 'passed')
        self.assertEqual([k for k, _ in findings], ['antigravity:1.6.3:passed'])

    def test_live_tests_run_once_per_new_unverified_version(self):
        calls = []
        def live(agent, version):
            calls.append((agent, version)); return 'passed'
        state = {}
        line, findings, state = compat.evaluate(state, VERIFIED, {'codex': '0.160.0', 'claude': '2.1.293'}, {}, live, NOW)
        self.assertEqual(calls, [('claude', '2.1.293')])
        self.assertTrue(line.startswith('ok '), line)
        self.assertEqual([k for k, _ in findings], ['claude:2.1.293:passed'])
        _, _, state = compat.evaluate(state, VERIFIED, {'codex': '0.160.0', 'claude': '2.1.293'}, {}, live, NOW)
        self.assertEqual(len(calls), 1)

    def test_failures_and_unsupported_versions_need_attention(self):
        line, findings, _ = compat.evaluate({}, VERIFIED, {'codex': '0.160.2', 'claude': '2.2.0'}, {}, lambda a, v: 'failed', NOW)
        self.assertTrue(line.startswith('attention '), line)
        self.assertIn('codex:0.160.2:failed', [k for k, _ in findings])
        self.assertIn('claude:2.2.0:unsupported', [k for k, _ in findings])

    def test_without_live_tests_nothing_is_recorded_as_checked(self):
        line, findings, state = compat.evaluate({}, VERIFIED, {'codex': '0.160.2', 'claude': None}, {}, None, NOW)
        self.assertIn('live tests not run', line)
        self.assertIn('claude not installed', line)
        self.assertEqual(state['checked'].get('codex', {}), {})
        self.assertEqual(findings, [])

    def test_published_versions_on_another_branch_are_reported_once_per_branch(self):
        latest = {'codex': '0.166.0', 'claude': '2.1.316'}
        line, findings, _ = compat.evaluate({}, VERIFIED, {'codex': '0.160.0', 'claude': '2.1.292'}, latest, None, NOW)
        self.assertTrue(line.startswith('ok '), line)
        self.assertIn('latest 0.166.0 (unsupported)', line)
        self.assertIn('latest 2.1.316 (same-minor)', line)
        self.assertEqual([k for k, _ in findings], ['codex:published:0.166'])


if __name__ == '__main__':
    unittest.main()
