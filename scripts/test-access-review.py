"""Access review script checks against throwaway databases, never the user's ledger."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import re
import sqlite3
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[1] / '.agents/skills/access-review/scripts/access_requests.py'
spec = importlib.util.spec_from_file_location('access_requests', SOURCE)
review = importlib.util.module_from_spec(spec)
spec.loader.exec_module(review)
SERVER = Path(__file__).resolve().parents[1] / 'ChatDirectoryRuntime/server.py'
server_spec = importlib.util.spec_from_file_location('chat_directory_server', SERVER)
server = importlib.util.module_from_spec(server_spec)
server_spec.loader.exec_module(server)

PROJECT = '1F04568B-EF17-43A6-8E75-9FD26E81373E'
SCHEMA = ('CREATE TABLE decisions (id INTEGER PRIMARY KEY AUTOINCREMENT, date REAL NOT NULL, chat TEXT, run TEXT, project TEXT, '
          'role TEXT NOT NULL, agent TEXT NOT NULL, tool TEXT NOT NULL, capability TEXT NOT NULL, target TEXT, decision TEXT NOT NULL, '
          'turn TEXT, audit INTEGER NOT NULL)')
LIFECYCLE = SCHEMA[:-1] + ', request_id TEXT, source TEXT, stage TEXT, outcome TEXT, rule_id TEXT, reason TEXT)'


class AccessReviewTests(unittest.TestCase):
    def run_script(self, rows, schema=SCHEMA, *arguments, extra=(), projects=(), chats=()):
        with tempfile.TemporaryDirectory() as tmp:
            ledger, metadata = Path(tmp) / 'ledger.sqlite', Path(tmp) / 'metadata.sqlite'
            with contextlib.closing(sqlite3.connect(ledger)) as connection, connection:
                connection.execute(schema)
                for row in rows:
                    connection.execute('INSERT INTO decisions (date, chat, project, role, agent, tool, capability, target, decision, audit) '
                                       'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)', row)
                for statement in extra:
                    connection.execute(statement)
            state = {'projects': [{'id': PROJECT, 'name': 'switchboard', 'path': '/work/app', 'accessPresets': ['github'],
                                   'sandboxCommands': ['zsh scripts/test.sh'], 'extraRoots': [{'path': '/work/notes', 'writable': False}]},
                                  *projects],
                     'chats': [{'id': 'C1', 'title': 'First'}, *chats]}
            with contextlib.closing(sqlite3.connect(metadata)) as connection, connection:
                connection.execute('CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB NOT NULL)')
                connection.execute("INSERT INTO state VALUES ('app', ?)", (json.dumps(state),))
            before = ledger.read_bytes()
            argv = ['access_requests', '--database', str(ledger), '--metadata', str(metadata), '--format', 'json', *arguments]
            output = io.StringIO()
            with patch.object(sys, 'argv', argv), contextlib.redirect_stdout(output):
                review.main()
            self.assertEqual(ledger.read_bytes(), before)
            text = output.getvalue()
            return json.loads(text) if '--format' not in arguments else text

    def app_state(self, state, chats=None):
        with tempfile.TemporaryDirectory() as tmp:
            metadata = Path(tmp) / 'metadata.sqlite'
            with contextlib.closing(sqlite3.connect(metadata)) as connection, connection:
                connection.execute('CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB NOT NULL)')
                connection.execute("INSERT INTO state VALUES ('app', ?)", (state if isinstance(state, bytes) else json.dumps(state).encode(),))
                if chats is not None:
                    connection.execute('CREATE TABLE chats (id TEXT PRIMARY KEY, insertion_seq INTEGER NOT NULL, payload BLOB NOT NULL)')
                    connection.executemany('INSERT INTO chats VALUES (?, ?, ?)', chats)
            return review.app_state(metadata)

    def test_app_state_reads_the_chat_table_and_refuses_unsupported_storage(self):
        def chat(name, title):
            return json.dumps({'id': name, 'title': title}).encode()
        state = {'identityVersion': 3, 'projects': [{'id': PROJECT}], 'chats': []}
        projects, chats = self.app_state(state, [('C2', 9, chat('C2', 'Second')), ('C1', 4, chat('C1', 'First'))])
        self.assertEqual(list(projects), [PROJECT])
        self.assertEqual([(key, value['title']) for key, value in chats.items()], [('C1', 'First'), ('C2', 'Second')])
        self.assertEqual(list(self.app_state({'identityVersion': 2, 'chats': [{'id': 'C1'}]})[1]), ['C1'])
        for stored, rows, code in (({**state, 'identityVersion': 4}, [], 'unsupported_version'), (b'\x01\x02', None, 'unsupported_format'),
                                   (state, [('C1', 1, b'\x02')], 'unsupported_format')):
            with self.subTest(code=code, rows=rows), self.assertRaisesRegex(SystemExit, code):
                self.app_state(stored, rows)

    def row(self, chat, capability, target, decision='asked', tool='Bash', age=60):
        return (time.time() - age, chat, PROJECT, 'developer', 'claude-code', tool, capability, target, decision, 0)

    def test_groups_by_folder_and_command_head_and_marks_open_rules(self):
        report = self.run_script([
            self.row('C1', 'read', '/tmp/probe-a/shot.png', tool='Read'),
            self.row('C2', 'read', '/private/tmp/x/y.png', tool='Read'),
            self.row('C3', 'read', '/tmp/probe-b/log.txt', tool='Read'),
            self.row('C1', 'shell', 'zsh scripts/test.sh --filter A > "$TMPDIR/t.log" 2>&1; code=$?; tail -5 "$TMPDIR/t.log"; exit $code', age=30),
            self.row('C2', 'shell', 'cd /work/app && zsh scripts/test.sh --filter B'),
            self.row('C1', 'shell', 'git push origin main', decision='used'),
            self.row('C1', 'read', '/work/notes/a.md', tool='Read', age=30 * 86400),
            self.row('C3', 'read', '/Users/x/Documents/test/a.png', tool='Read'),
        ])
        groups = {(g['capability'], g['target']): g for g in report['groups']}
        self.assertEqual(groups[('read', '/private/tmp')]['chats'], 3)
        test = groups[('shell', 'zsh scripts/test.sh')]
        self.assertEqual((test['requests'], test['chats']), (2, 2))
        self.assertIn('command zsh scripts/test.sh', test['alreadyOpenBy'])
        self.assertEqual(test['examples'][0]['chat'], 'switchboard-chat:C1')
        self.assertEqual(test['examples'][0]['title'], 'First')
        self.assertEqual(report['requests'], 6)
        self.assertEqual(report['oneOff']['switchboard']['groups'], 1)

    def test_reasons_are_counted_per_group_and_shown(self):
        rows = [self.row('C1', 'shell', 'swift build'), self.row('C2', 'shell', 'swift build --verbose'),
                self.row('C2', 'shell', 'swift build -c release', decision='denied')]
        # Lifecycle rows: requested with a reason; the old row without one stays legacy.
        reasons = ["UPDATE decisions SET request_id = 'r' || id, stage = 'requested', reason = 'sandboxed' WHERE id = 1",
                   "UPDATE decisions SET request_id = 'r' || id, stage = 'requested', reason = 'denyList' WHERE id = 3"]
        report = self.run_script(rows, LIFECYCLE, extra=reasons)
        group = next(g for g in report['groups'] if g['target'] == 'swift build')
        self.assertEqual(group['reasons'], {'sandboxed': 1, 'denyList': 1})
        markdown = self.run_script(rows, LIFECYCLE, '--format', 'md', extra=reasons)
        self.assertIn('reasons sandboxed 1, denyList 1', markdown)

    def test_keychain_items_are_listed_per_project_even_without_requests(self):
        wiki = {'id': 'B2E0C0DE-0000-4000-8000-000000000001', 'name': 'psy-wiki', 'path': '/work/wiki',
                'keychainItems': [{'service': 'deepgram-api'}, {'service': 'openai', 'account': 'me@example.com'}]}
        rows = [self.row('C1', 'shell', 'swift build'), self.row('C2', 'shell', 'swift build -v')]
        report = self.run_script(rows, projects=[wiki])
        self.assertEqual(report['settings']['psy-wiki']['keychainItems'], ['deepgram-api', 'openai (me@example.com)'])
        # Negative: a project without items has no key, so nothing is listed for it.
        self.assertNotIn('keychainItems', report['settings']['switchboard'])
        markdown = self.run_script(rows, SCHEMA, '--format', 'md', projects=[wiki])
        self.assertIn("## Keychain items (each one's secret is readable by the project's agents)", markdown)
        self.assertIn('- psy-wiki: `deepgram-api`; `openai (me@example.com)`', markdown)
        self.assertNotIn('- switchboard: `', markdown)
        # Without any item the section is absent.
        self.assertNotIn('Keychain items', self.run_script(rows, SCHEMA, '--format', 'md'))

    def test_old_ledger_without_reason_column_reads_without_reasons(self):
        report = self.run_script([self.row('C1', 'shell', 'swift build'), self.row('C2', 'shell', 'swift build -v')])
        self.assertEqual(report['groups'][0]['reasons'], {})

    def test_chat_lookup_counts_denied_commands_retried_in_the_same_turn(self):
        with tempfile.TemporaryDirectory() as tmp:
            ledger = Path(tmp) / 'capability-ledger.sqlite'
            with contextlib.closing(sqlite3.connect(ledger)) as connection, connection:
                connection.execute(SCHEMA)
                for chat, turn, target, decision in [
                        ('C1', 't1', 'pgrep -f app', 'used'),          # the call itself, before the denial
                        ('C1', 't1', 'pgrep -f app', 'hookDenied'),
                        ('C1', 't1', 'pgrep -f app', 'asked'),         # retried, any decision
                        ('C1', 't1', 'sudo ls', 'denied'),            # never retried
                        ('C1', 't1', 'log show', 'denied'),
                        ('C1', 't2', 'log show', 'used'),             # another turn is not a retry
                        ('C2', 't1', 'sudo ls', 'used')]:              # another chat is not a retry
                    connection.execute('INSERT INTO decisions (date, chat, role, agent, tool, capability, target, decision, turn, audit) '
                                       "VALUES (?, ?, 'developer', 'claude', 'Bash', 'shell', ?, ?, ?, 0)", (time.time(), chat, target, decision, turn))
            before = ledger.read_bytes()
            self.assertEqual(server.denied_then_retried(tmp, 'C1'), {'denied': 3, 'retried': 1})
            self.assertEqual(server.denied_then_retried(tmp, 'C3'), {'denied': 0, 'retried': 0})
            # Old ledger without `reason`: refused requests still read, without the key.
            self.assertTrue(all('reason' not in row for row in server.refused_requests(tmp, 'C1')))
            self.assertEqual(ledger.read_bytes(), before)
            with contextlib.closing(sqlite3.connect(ledger)) as connection, connection:
                connection.execute('ALTER TABLE decisions ADD COLUMN reason TEXT')
                connection.execute("UPDATE decisions SET reason = 'denyList' WHERE target = 'sudo ls'")
            self.assertIn({'decision': 'denied', 'reason': 'denyList'},
                          [{k: row[k] for k in ('decision', 'reason') if k in row} for row in server.refused_requests(tmp, 'C1')])
            self.assertEqual(server.denied_then_retried(Path(tmp) / 'missing', 'C1'), None)

    def test_missing_column_fails_with_a_clear_error(self):
        with self.assertRaises(SystemExit) as stop, contextlib.redirect_stderr(io.StringIO()):
            self.run_script([], SCHEMA.replace(', audit INTEGER NOT NULL', ''))
        self.assertIn("lacks columns ['audit']", str(stop.exception.code))

    def test_app_enums_and_presets_are_read_from_sources(self):
        self.assertIn('writeOutside', review.swift_cases(review.RECORD_SOURCE, 'Capability'))
        self.assertIn('hookAsked', review.swift_cases(review.RECORD_SOURCE, 'Decision'))
        self.assertIn('git push', review.presets()['github']['unsandboxed'])
        self.assertEqual(review.presets()['_base']['unsandboxed'], ['ps', 'sysctl -n'])

    def test_lifecycle_counts_one_presentation_across_run_finalization(self):
        base = dict(chat='C1', agent='codex', turn='t1', request_id='request-1', audit=0,
                    decision='asked', tool='mcpElicitation', run='active')
        rows = [{**base, 'stage': 'requested'},
                {**base, 'stage': 'presented', 'tool': 'interaction'},
                {**base, 'stage': 'responded', 'decision': 'answered'},
                {**base, 'stage': 'resolved', 'run': None}]
        entries = list(review.request_lifecycles(rows))
        self.assertEqual(len(entries), 1)
        representative, events, interrupted, legacy = entries[0]
        self.assertEqual(representative['tool'], 'mcpElicitation')
        self.assertEqual(len(events), 4)
        self.assertTrue(interrupted)
        self.assertFalse(legacy)

    def test_unused_grants_flag_unseen_folders_commands_and_keychain_items_with_origins(self):
        extra_project = {
            'id': 'C3E0C0DE-0000-4000-8000-000000000002', 'name': 'demo', 'path': '/work/demo',
            'extraRoots': [{'path': '/work/used-dir', 'writable': False}, {'path': '/work/stale-dir', 'writable': True}],
            'sandboxCommands': ['make build', 'legacy-tool'],
            'keychainItems': [{'service': 'used-api'}, {'service': 'stale-api', 'account': 'bot'}],
            'grantOrigins': {
                'folder:/work/stale-dir': {'addedAt': 786_000_000, 'source': 'proposal', 'reason': 'old migration'},
                'keychain:stale-api (bot)': {'addedAt': 786_000_000, 'source': 'settings'},
            },
        }
        pid = extra_project['id']
        rows = [
            (time.time() - 30, 'C1', pid, 'developer', 'claude-code', 'Read', 'read', '/work/used-dir/readme.md', 'used', 0),
            (time.time() - 25, 'C1', pid, 'developer', 'claude-code', 'Bash', 'shell', 'make build --release', 'used', 0),
            (time.time() - 20, 'C1', pid, 'developer', 'claude-code', 'Bash', 'shell', 'security find-generic-password -s used-api -w', 'used', 0),
            # Denied attempts do not count as usage.
            (time.time() - 15, 'C1', pid, 'developer', 'claude-code', 'Bash', 'shell', 'legacy-tool --run', 'denied', 0),
        ]
        report = self.run_script(rows, projects=[extra_project])
        unused = report['unusedGrants']['demo']
        self.assertEqual([(e['kind'], e['grant']) for e in unused], [
            ('folder', '/work/stale-dir (write)'),
            ('command', 'legacy-tool'),
            ('keychain', 'stale-api (bot)'),
        ])
        self.assertIn('old migration', unused[0]['origin'])
        self.assertIn('settings', unused[2]['origin'])
        md = self.run_script(rows, SCHEMA, '--format', 'md', projects=[extra_project])
        self.assertIn('## Unused grants in this window (candidates to remove)', md)
        self.assertIn('folder `/work/stale-dir (write)`', md)
        self.assertIn('command `legacy-tool`', md)
        self.assertIn('keychain `stale-api (bot)`', md)

    def test_ssh_targets_are_listed_without_keys_and_flagged_when_unused(self):
        demo = {'id': 'D', 'name': 'demo', 'path': '/work/demo',
                'sshTargets': [{'user': 'ci', 'host': 'build.example.com', 'keyName': 'secret_key_a'},
                               {'user': 'ci', 'host': 'build.example', 'keyName': 'secret_key_b', 'port': 2222},
                               {'user': 'ops', 'host': 'db.example.com', 'keyName': 'secret_key_c'}],
                'grantOrigins': {'ssh:ci@build.example': {'addedAt': 786_000_000, 'source': 'proposal', 'reason': 'old deploy'}}}
        rows = [(time.time() - 30, 'C1', 'D', 'developer', 'claude-code', 'Bash', 'shell', target, decision, 0)
                for target, decision in (('/usr/bin/rsync -a out ci@build.example.com:/srv', 'used'),
                                         ('ssh ops@db.example.com uptime', 'denied'))]
        report = self.run_script(rows, projects=[demo])
        self.assertEqual(report['settings']['demo']['sshTargets'], ['ci@build.example.com', 'ci@build.example:2222', 'ops@db.example.com'])
        self.assertNotIn('sshTargets', report['settings']['switchboard'])
        unused = [e for e in report['unusedGrants']['demo'] if e['kind'] == 'ssh']
        # A longer host is another target, and a denied command is no use.
        self.assertEqual([e['grant'] for e in unused], ['ci@build.example:2222', 'ops@db.example.com'])
        self.assertIn('old deploy', unused[0]['origin'])
        self.assertNotIn('origin', unused[1])
        markdown = self.run_script(rows, SCHEMA, '--format', 'md', projects=[demo])
        self.assertIn('## SSH targets\n- demo: `ci@build.example.com`; `ci@build.example:2222`; `ops@db.example.com`', markdown)
        self.assertIn('ssh `ci@build.example:2222` (', markdown)
        self.assertNotIn('secret_key', json.dumps(report) + markdown)
        self.assertNotIn('SSH', self.run_script(rows, SCHEMA, '--format', 'md'))

    def test_active_chats_with_ssh_are_reported(self):
        ssh = {'projectID': PROJECT, 'roleAddOns': ['mail', 'ssh']}
        chats = [{**ssh, 'id': 'S1', 'title': 'Deploy'}, {**ssh, 'id': 'S2', 'title': 'Old', 'archived': True},
                 {**ssh, 'id': 'S3', 'title': 'Routine', 'scheduledRecord': 'R'},
                 {'id': 'S4', 'title': 'Mail', 'projectID': PROJECT, 'roleAddOns': ['mail']},
                 {**ssh, 'id': 'S5', 'title': 'Other', 'projectID': 'D'}]
        demo = {'id': 'D', 'name': 'demo', 'path': '/work/demo'}
        report = self.run_script([], projects=[demo], chats=chats)
        self.assertEqual(report['sshChats'], [{'project': 'switchboard', 'chat': 'switchboard-chat:S1', 'title': 'Deploy'},
                                              {'project': 'demo', 'chat': 'switchboard-chat:S5', 'title': 'Other'}])
        only = self.run_script([], SCHEMA, '--project', 'demo', projects=[demo], chats=chats)
        self.assertEqual([item['chat'] for item in only['sshChats']], ['switchboard-chat:S5'])
        markdown = self.run_script([], SCHEMA, '--format', 'md', projects=[demo], chats=chats)
        self.assertIn('## Chats with active SSH access\n- switchboard: switchboard-chat:S1 «Deploy»', markdown)
        self.assertNotIn('sshChats', self.run_script([]))

    def test_old_mail_approvals_are_not_audit_observations(self):
        fixed = review.MAIL_AUDIT_FIXED
        self.assertFalse(review.is_audit({'tool': 'switchboard_mail.mail_send', 'audit': 1, 'date': fixed - 1}))
        self.assertTrue(review.is_audit({'tool': 'switchboard_mail.mail_send', 'audit': 1, 'date': fixed}))
        self.assertTrue(review.is_audit({'tool': 'Bash', 'audit': 1, 'date': fixed - 1}))
        self.assertFalse(review.is_audit({'tool': 'Bash', 'audit': 0, 'date': fixed - 1}))
        rows = [(fixed - 60, chat, PROJECT, 'developer', 'claude', tool, 'connectorWrite', None, 'denied', 1)
                for chat in ('C1', 'C2') for tool in ('switchboard_mail.mail_send', 'other_tool')]
        report = self.run_script(rows, SCHEMA, '--since', '2026-12-01')
        decisions = {group['target']: group['decisions'] for group in report['groups']}
        self.assertEqual(decisions, {'switchboard_mail.mail_send': {'denied': 2}, 'other_tool': {'denied (audit)': 2}})

    def test_coordinator_decisions_have_their_own_section(self):
        rows = [self.row('C1', 'shell', 'rm -rf /work/app/.build', decision=decision, age=60 - i)
                for i, decision in enumerate(['asked', 'allowed', 'asked', 'denied', 'asked', 'asked'] + ['allowed'] * 8 + ['denied', 'allowed', 'used', 'denied', 'allowed', 'denied', 'allowed', 'denied', 'used',
                                                                                                                             'allowed', 'allowed', 'denied', 'denied', 'allowed', 'allowed', 'allowed', 'denied', 'denied', 'allowed', 'denied', 'allowed', 'allowed', 'denied', 'allowed', 'allowed']
                                             + ['allowed'] * 6 + ['denied', 'allowed', 'allowed', 'allowed', 'denied', 'allowed', 'allowed', 'denied'])]
        reasons = [(2, 'coordinatorAllowOnce'), (3, 'coordinatorEscalated'), (4, 'coordinatorManualDeny'), (5, 'coordinatorTrialAllow'),
                   (6, 'coordinatorTrialEscalate'), (7, 'coordinatorLaunchHandoff'), (8, 'coordinatorLaunchPlan'), (9, 'coordinatorAdvancePlan'),
                   (10, 'coordinatorPausePlan'), (11, 'coordinatorResumePlan'), (12, 'coordinatorEnableAutoAdvance'),
                   (13, 'coordinatorDisableAutoAdvance'), (14, 'coordinatorEditPlan'), (15, 'coordinatorLaunchRefused'),
                   (16, 'autonomyTriageRun'), (17, 'autonomySelfBrickRolledBack'), (18, 'autonomyProtectedPathBlocked'),
                   (19, 'autonomyFixLaunched'), (20, 'autonomyFixQuarantined'), (21, 'autonomyAutoPublishAllowed'),
                   (22, 'autonomyCircuitBreakerTripped'), (23, 'autonomyStalledTaskStopped'),
                   (24, 'coordinatorRestoreDismissedStep'), (25, 'coordinatorNarrowNoSecretsLaunch'),
                   (26, 'autonomyNarrowAccessBlocked'), (27, 'autonomyLaunchGateRefused'),
                   (28, 'coordinatorQueuePlan'), (29, 'coordinatorDequeuePlan'), (30, 'autonomyPlanQueueLaunched'),
                   (31, 'autonomyPlanQueueBlocked'), (32, 'autonomyPlanQueueExpired'),
                   (33, 'autonomyBacklogStatusUpdated'), (34, 'autonomyBacklogPromotionRefused'),
                   (35, 'autonomyBacklogGroomed'), (36, 'autonomyBacklogExecLaunched'), (37, 'autonomyBacklogExecQuarantined'),
                   (38, 'autonomyBacklogExecBranchReady'), (39, 'autonomyBacklogExecPublished'),
                   (40, 'autonomyBacklogAutoReadyPromoted'), (41, 'autonomyBacklogAutoReadyCancelled'),
                   (42, 'autonomyWakeupTriaged'), (43, 'autonomyWakeupParked'), (44, 'autonomyIdleTakeoverTriaged'),
                   (45, 'autonomyIdleTakeoverDelivered'), (46, 'autonomyIdleTakeoverEscalated'),
                   (47, 'autonomyAssistantInvestigated'), (48, 'autonomyAssistantShadowLogged'), (49, 'autonomyAssistantDecided'),
                   (50, 'autonomyAssistantGateRefused'), (51, 'autonomyAssistantRecoveryDispatched'),
                   (52, 'autonomyAssistantRedoRequested'), (53, 'autonomyBacklogExecNeedsNetwork')]
        extra = [f"UPDATE decisions SET request_id = 'r', turn = 't', source = '{'autonomy' if reason.startswith('autonomy') else 'coordinator'}', reason = '{reason}' WHERE id = {row}" for row, reason in reasons]
        report = self.run_script(rows, LIFECYCLE, extra=extra)
        decisions = report['coordinatorDecisions']
        self.assertEqual(decisions['counts'], {reason: 1 for _, reason in reasons})
        self.assertEqual(set(review.COORDINATOR_REASONS), set(decisions['counts']))
        self.assertNotIn('unknownReasons', decisions)
        self.assertEqual([item['reason'] for item in decisions['items']], [reason for _, reason in reversed(reasons)])
        # The agent's request is still one request, and the coordinator's rows add none.
        self.assertEqual((report['requests'], report['records']), (1, 1))
        # Markdown lists the newest 40 only, so the oldest row needs a shorter ledger.
        markdown = self.run_script(rows[:20], LIFECYCLE, '--format', 'md', extra=extra[:19])
        self.assertIn('## Coordinator decisions', markdown)
        self.assertIn('coordinatorAllowOnce (allowed): `rm -rf /work/app/.build`', markdown)
        self.assertNotIn('Coordinator decisions', self.run_script(rows[:1], SCHEMA, '--format', 'md'))
        other = self.run_script(rows, LIFECYCLE, '--project', 'demo', extra=extra,
                                projects=[{'id': 'D', 'name': 'demo', 'path': '/work/demo'}])
        self.assertNotIn('coordinatorDecisions', other)

    def test_every_shared_reason_of_the_app_is_a_coordinator_reason(self):
        source = (Path(__file__).resolve().parents[1] / 'Sources/AgentContract/AgentRuntimeEvents.swift').read_text()
        body = re.search(r'public enum Reason \{(.*?)\n    \}', source, re.S).group(1)
        constants = re.findall(r'static let (\w+) = "(\w+)"', body)
        self.assertEqual(len(constants), body.count('static let '))
        self.assertIn(('autonomyBacklogExecNeedsNetwork', 'autonomyBacklogExecNeedsNetwork'), constants)
        self.assertEqual([name for name, value in constants if name != value], [])
        self.assertEqual({value for _, value in constants} - set(review.COORDINATOR_REASONS), set())

    def test_execution_response_and_audit_do_not_invent_user_interruptions(self):
        base = dict(chat='C1', agent='codex', turn='t1', request_id='request-1', audit=0,
                    decision='used', tool='browser_read', run=None)
        self.assertEqual(list(review.request_lifecycles([
            {**base, 'stage': 'started'}, {**base, 'stage': 'completed'}])), [])
        self.assertEqual(list(review.request_lifecycles([
            {**base, 'stage': 'responded', 'decision': 'answered'}])), [])
        entries = list(review.request_lifecycles([
            {**base, 'stage': 'requested', 'decision': 'asked', 'audit': 1},
            {**base, 'stage': 'presented', 'decision': 'asked', 'audit': 1}]))
        self.assertEqual(len(entries), 1)
        self.assertTrue(entries[0][2])


if __name__ == '__main__':
    unittest.main()
