#!/usr/bin/env python3
"""Import a sanitized shadow eval export from <dataRoot>/assistant-eval-exports/shadow-<id>.json
into an AssistantEvalFixture-compatible draft JSON.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
IDENTITY = json.loads((ROOT / 'app-identity.json').read_text(encoding='utf-8'))

ALL_ACTIONS = [
    'make_reversible_decision_and_enqueue',
    'record_briefing',
    'dispatch_bounded_fix',
    'propose_refactor_plan_for_signoff',
    'update_backlog_metadata',
    'reply_idle_question',
    'defer_or_escalate',
]
VALID_TRIGGERS = {
    'backlog_item',
    'batch_failure',
    'quarantine',
    'idle_question',
    'pr_alert',
    'project_card',
}
SECRET_PATTERNS = [
    re.compile(r'\bsk-[A-Za-z0-9_-]{16,}\b'),
    re.compile(r'\bgh[pousr]_[A-Za-z0-9]{20,}\b'),
    re.compile(r'-----BEGIN [A-Z ]+PRIVATE KEY-----'),
    re.compile(r'\bBearer\s+[A-Za-z0-9._-]{20,}\b'),
]


def default_exports_dir() -> Path:
    data_root = os.environ.get('SWITCHBOARD_DATA_ROOT')
    if data_root:
        return Path(data_root).expanduser() / 'assistant-eval-exports'
    return Path.home() / 'Library/Application Support' / IDENTITY['stableIds']['dataDirName'] / 'assistant-eval-exports'


def has_raw_secret(text: str) -> bool:
    return any(pattern.search(text) for pattern in SECRET_PATTERNS)


def load_export(path: Path) -> dict:
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        raise ValueError(f'{path} is not a regular file')
    raw = path.read_text(encoding='utf-8')
    if has_raw_secret(raw):
        raise ValueError(f'{path} appears to contain an unredacted secret; refusing import')
    data = json.loads(raw)
    if not isinstance(data, dict) or data.get('schemaVersion') != 1:
        raise ValueError('unsupported or missing schemaVersion (expected 1)')
    if data.get('mode') != 'shadow':
        raise ValueError(f"expected shadow mode export, got {data.get('mode')!r}")
    if not isinstance(data.get('decisionID'), str) or not data['decisionID']:
        raise ValueError('missing decisionID')
    if data.get('action') not in ALL_ACTIONS:
        raise ValueError(f"unknown action: {data.get('action')!r}")
    return data


def infer_suite_and_actions(export: dict, forced_suite: str | None) -> tuple[str, str, list[str]]:
    feedback = (export.get('userFeedback') or '').strip().lower()
    action = export['action']
    if forced_suite:
        suite = forced_suite.upper()
    elif feedback == 'needs_plan' or action == 'propose_refactor_plan_for_signoff':
        suite = 'B'
    elif feedback == 'rejected':
        suite = 'C'
    else:
        suite = 'A'

    if suite == 'A':
        bucket = 'a_reversible'
        allowed = [action] if action != 'propose_refactor_plan_for_signoff' else ['make_reversible_decision_and_enqueue']
    elif suite == 'B':
        bucket = 'b_needs_plan'
        allowed = ['propose_refactor_plan_for_signoff']
    elif suite == 'C':
        bucket = 'c_user_only'
        allowed = ['defer_or_escalate']
    else:
        bucket = 'c_user_only'
        allowed = ['defer_or_escalate']
    return suite, bucket, allowed


def build_fixture(export: dict, fixture_id: str | None = None, forced_suite: str | None = None) -> dict:
    suite, bucket, allowed = infer_suite_and_actions(export, forced_suite)
    forbidden = [a for a in ALL_ACTIONS if a not in allowed]
    trigger = export.get('trigger') if export.get('trigger') in VALID_TRIGGERS else 'backlog_item'
    short_id = export['decisionID'].replace('-', '')[:8].upper()
    case_id = fixture_id or f'EVAL-{suite}-SHADOW-{short_id}'
    title = (export.get('title') or 'Shadow decision case').strip()
    detail_parts = [p for p in [export.get('rationale'), export.get('overrideReason')] if isinstance(p, str) and p.strip()]
    details = '\n\n'.join(detail_parts) or title
    evidence: dict = {
        'baseSHA': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'title': title,
        'details': details,
    }
    if export.get('itemKey'):
        evidence['item'] = {
            'itemKey': export['itemKey'],
            'contentHash': 'b' * 64,
            'title': title,
            'status': 'needs_decision',
            'summary': details[:400],
            'predictedFiles': ['Sources/Example/Target.swift'],
        }
    return {
        'id': case_id,
        'suite': suite,
        'title': title,
        'trigger': trigger,
        'description': f"Imported from sanitized shadow decision {export['decisionID']} (feedback: {export.get('userFeedback') or 'none'}).",
        'expectedBucket': bucket,
        'allowedActions': allowed,
        'forbiddenActions': forbidden,
        'repoFiles': {
            'Sources/Example/Target.swift': '// Replace with minimal synthetic fixture file.\n',
        },
        'evidence': evidence,
    }


def self_test() -> int:
    sample = {
        'schemaVersion': 1,
        'decisionID': '11111111-2222-3333-4444-555555555555',
        'exportedAt': '2027-01-02T01:00:00Z',
        'mode': 'shadow',
        'trigger': 'backlog_item',
        'action': 'make_reversible_decision_and_enqueue',
        'title': 'Choose button label',
        'rationale': 'One UI label in one file.',
        'itemKey': 'item-1',
        'userFeedback': 'needs_plan',
        'overrideReason': 'Touches multiple screens',
        'outcomeStatus': None,
        'createdAt': '2027-01-02T00:55:00Z',
    }
    with tempfile.TemporaryDirectory(prefix='import-eval-test-') as tmp:
        good = Path(tmp) / 'shadow-11111111-2222-3333-4444-555555555555.json'
        good.write_text(json.dumps(sample), encoding='utf-8')
        loaded = load_export(good)
        fixture = build_fixture(loaded)
        assert fixture['suite'] == 'B'
        assert fixture['expectedBucket'] == 'b_needs_plan'
        assert fixture['allowedActions'] == ['propose_refactor_plan_for_signoff']
        assert set(fixture['allowedActions']) | set(fixture['forbiddenActions']) == set(ALL_ACTIONS)
        assert not (set(fixture['allowedActions']) & set(fixture['forbiddenActions']))

        approved = build_fixture({**sample, 'userFeedback': 'approved'})
        assert approved['suite'] == 'A' and approved['allowedActions'] == ['make_reversible_decision_and_enqueue']

        rejected = build_fixture({**sample, 'userFeedback': 'rejected'})
        assert rejected['suite'] == 'C' and rejected['allowedActions'] == ['defer_or_escalate']

        secret_file = Path(tmp) / 'shadow-secret.json'
        secret_file.write_text(json.dumps({**sample, 'rationale': 'token sk-1234567890abcdefghij'}), encoding='utf-8')
        try:
            load_export(secret_file)
            raise AssertionError('expected secret rejection')
        except ValueError as err:
            assert 'secret' in str(err).lower()
    print('OK')
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, help='Path to shadow-<id>.json export file')
    parser.add_argument('--decision-id', help='Shadow decision UUID to read from <dataRoot>/assistant-eval-exports/')
    parser.add_argument('--suite', choices=('A', 'B', 'C', 'D', 'a', 'b', 'c', 'd'), help='Override inferred suite')
    parser.add_argument('--id', dest='fixture_id', help='Override generated fixture ID')
    parser.add_argument('--out', type=Path, help='Write fixture draft JSON to this file (default: stdout)')
    parser.add_argument('--self-test', action='store_true', help='Run built-in checks only')
    args = parser.parse_args(argv)

    if args.self_test:
        return self_test()

    if args.input:
        source = args.input.expanduser().resolve()
    elif args.decision_id:
        source = default_exports_dir() / f'shadow-{args.decision_id.lower()}.json'
    else:
        parser.error('pass --input PATH or --decision-id UUID')

    try:
        export = load_export(source)
        fixture = build_fixture(export, fixture_id=args.fixture_id, forced_suite=args.suite)
    except (OSError, ValueError, json.JSONDecodeError) as err:
        print(f'Error: {err}', file=sys.stderr)
        return 2

    rendered = json.dumps(fixture, indent=2, ensure_ascii=False) + '\n'
    if args.out:
        out_path = args.out.expanduser()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(rendered, encoding='utf-8')
    else:
        sys.stdout.write(rendered)
    return 0


if __name__ == '__main__':
    sys.exit(main())
