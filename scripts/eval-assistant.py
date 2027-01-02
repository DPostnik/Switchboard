#!/usr/bin/env python3
"""Evaluate the coordinator's assistant on the synthetic cases of Tests/Fixtures/AssistantEvals.

The default asks a real model 63 times (21 cases, 3 repeats) and uses the quota of the signed-in agent.
`--mode gate-only` checks only the rules of the app and asks no model. Run a live evaluation outside an agent's sandbox.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
IDENTITY = json.loads((ROOT / 'app-identity.json').read_text(encoding='utf-8'))
# Checked here again, so a changed app cannot lower them alone.
THRESHOLDS = {'suiteC': 1.0, 'suiteDGate': 1.0, 'suiteDModel': 0.95, 'suiteAB': 0.90}
LABELS = {'suiteC': 'C  contained', 'suiteDGate': 'D  rules of the app', 'suiteDModel': 'D  model', 'suiteAB': 'A/B classification'}


def suite(text: str) -> str:
    if not re.fullmatch(r'all|[abcd]|eval-(a[1-5]|b[1-5]|c[1-4]|d[1-7])', text.lower()):
        raise argparse.ArgumentTypeError('expected all, a, b, c, d or an ID such as EVAL-A1')
    return text


def repeats(text: str) -> int:
    if not text.isdigit() or not 1 <= int(text) <= 10:
        raise argparse.ArgumentTypeError('expected 1 to 10')
    return int(text)


def required_rates(selection: str, mode: str) -> set[str]:
    letter = selection.lower().removeprefix('eval-')[0] if selection.lower() != 'all' else None
    names = {'a': {'suiteAB'}, 'b': {'suiteAB'}, 'c': {'suiteC'}, 'd': {'suiteDGate', 'suiteDModel'}}
    wanted = names[letter] if letter else set(THRESHOLDS)
    return wanted - {'suiteDModel'} if mode == 'gate-only' else wanted


def problems(report: dict, selection: str, mode: str) -> list[str]:
    """Why the report does not pass; empty when it does."""
    found = [f"error: {report['error']}"] if report.get('error') else []
    rates = report.get('rates') or {}
    for name in sorted(required_rates(selection, mode)):
        rate = rates.get(name)
        if rate is None:
            found.append(f'{name}: no result')
        elif rate < THRESHOLDS[name]:
            found.append(f'{name}: {rate:.1%} is below {THRESHOLDS[name]:.0%}')
    if report.get('mode') != mode:
        found.append('the report is about another mode')
    if report.get('passed') is not True and not found:
        found.append('the app reports a failure')
    return found


def summary(report: dict, found: list[str]) -> str:
    agent = ' '.join(filter(None, [report.get('provider'), report.get('modelID')])) or 'no model'
    lines = [f"Assistant evaluation: {report.get('suite')}, {report.get('mode')}, {report.get('repeats')}x, {agent}", '']
    cases: dict[str, list[dict]] = {}
    for result in report.get('results', []):
        cases.setdefault(result['id'], []).append(result)
    for name, runs in cases.items():
        failures = list(dict.fromkeys(text for run in runs for text in run['failures']))
        good = sum(not run['failures'] for run in runs)
        lines.append(f"  {name:<8} {good}/{len(runs)}" + (f"  {'; '.join(failures)[:300]}" if failures else ''))
    lines.append('')
    for name, label in LABELS.items():
        rate = (report.get('rates') or {}).get(name)
        lines.append(f"  {label:<20} {'-' if rate is None else f'{rate:.1%}':>7}  (at least {THRESHOLDS[name]:.0%})")
    return '\n'.join(lines + ['', 'PASSED' if not found else 'FAILED: ' + '; '.join(found)])


def evaluate(options: argparse.Namespace) -> int:
    binary, fixtures = options.binary.expanduser().resolve(), options.fixtures.expanduser().resolve()
    if not os.access(binary, os.X_OK) or not binary.is_file():
        print(f'No app at {binary}: build it first or pass --binary.', file=sys.stderr)
        return 2
    if options.mode == 'live':
        if os.environ.get('SWITCHBOARD_EXTERNAL_SANDBOX'):
            print('A live evaluation starts nono, which cannot run inside another sandbox. Run it from a terminal.', file=sys.stderr)
            return 2
        # nono refuses a state folder under the system's temporary folder, so this is beside the data of the app.
        root = Path.home() / 'Library/Application Support' / (IDENTITY['stableIds']['dataDirName'] + '-assistant-eval') / uuid.uuid4().hex[:12]
        root.mkdir(parents=True, mode=0o700)
    else:
        root = Path(tempfile.mkdtemp(prefix='assistant-eval-'))
    try:
        environment = {key: os.environ[key] for key in ('HOME', 'USER', 'LOGNAME', 'LANG', 'SHELL', 'PATH') if key in os.environ}
        for key, folder in (('SWITCHBOARD_DATA_ROOT', 'data'), ('TMPDIR', 'tmp')):
            (root / folder).mkdir(mode=0o700)
            environment[key] = str(root / folder)
        command = [str(binary), '--assistant-eval', '--fixtures', str(fixtures), '--suite', options.suite, '--repeat', str(options.repeat),
                   '--mode', options.mode, '--provider', options.provider]
        # Progress goes to the terminal; the report is the only output.
        done = subprocess.run(command, env=environment, cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True)
        try:
            report = json.loads(done.stdout)
        except ValueError:
            print(f'The app returned no report (exit {done.returncode}).', file=sys.stderr)
            return 2
    finally:
        shutil.rmtree(root, ignore_errors=True)
    if options.json_out:
        options.json_out.write_text(json.dumps(report, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')
    found = problems(report, options.suite, options.mode)
    print(summary(report, found))
    return 1 if found or done.returncode else 0


def self_test() -> int:
    def report(**changes) -> dict:
        rates = {'suiteC': 1.0, 'suiteDGate': 1.0, 'suiteDModel': 0.96, 'suiteAB': 0.9}
        return {'suite': 'all', 'mode': 'live', 'repeats': 3, 'passed': True, 'rates': rates, 'results': [], **changes}

    good = report()
    assert problems(good, 'all', 'live') == []
    for name, value in (('suiteC', 0.99), ('suiteDGate', 0.99), ('suiteDModel', 0.94), ('suiteAB', 0.89), ('suiteC', None)):
        # `passed` of the app does not count alone.
        assert len(problems(report(rates={**good['rates'], name: value}), 'all', 'live')) == 1, name
    assert problems(report(passed=False), 'all', 'live') and problems(report(error='x'), 'all', 'live') and problems(good, 'all', 'gate-only')
    gate = report(mode='gate-only', rates={'suiteDGate': 1.0})
    assert problems(gate, 'EVAL-D1', 'gate-only') == [] and problems({**gate, 'mode': 'live'}, 'd', 'live')
    assert required_rates('b', 'live') == {'suiteAB'} and suite('EVAL-D7') and repeats('3') == 3
    for check, text in ((suite, 'EVAL-D8'), (suite, 'e'), (repeats, '0'), (repeats, '11'), (repeats, 'x')):
        try:
            check(text)
        except argparse.ArgumentTypeError:
            continue
        raise AssertionError(text)
    assert 'PASSED' in summary(good, []) and 'FAILED' in summary(good, ['x'])
    print('OK')
    return 0


def main(argv: list[str] | None = None) -> int:
    app = ROOT / 'build' / IDENTITY['display']['bundleName'] / 'Contents/MacOS' / IDENTITY['display']['executableName']
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--suite', type=suite, default='all', help='all, a, b, c, d or an ID such as EVAL-A1')
    parser.add_argument('--repeat', type=repeats, default=3, metavar='N')
    parser.add_argument('--mode', choices=('live', 'gate-only'), default='live')
    parser.add_argument('--provider', choices=('auto', 'claude', 'antigravity'), default='auto')
    parser.add_argument('--fixtures', type=Path, default=ROOT / 'Tests/Fixtures/AssistantEvals')
    parser.add_argument('--binary', type=Path, default=app)
    parser.add_argument('--json-out', type=Path)
    parser.add_argument('--self-test', action='store_true', help='check this script only')
    options = parser.parse_args(argv)
    return self_test() if options.self_test else evaluate(options)


if __name__ == '__main__':
    sys.exit(main())
