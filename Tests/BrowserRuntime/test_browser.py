import json
from pathlib import Path
import subprocess
import sys
import tempfile
import tarfile
import hashlib
import base64
from unittest.mock import patch, Mock
import time
import unittest

import os as _os, sys as _sys
from pathlib import Path as _Path
_RUNTIME = _Path(_os.environ.get('BROWSER_RUNTIME_UNDER_TEST', _Path(__file__).resolve().parents[2] / 'BrowserRuntime')).resolve()
if str(_RUNTIME) not in _sys.path:
    _sys.path.insert(0, str(_RUNTIME))
import server
from server import Browser, Rejected, dispatch
from transport import StdioRPC, TransportError
import install


def envelope(value):
    return {'content': [{'type': 'text', 'text': 'Script ran on page and returned:\n```json\n' + json.dumps(value) + '\n```'}]}


class BrowserTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.calls = []

        def rpc(name, args):
            self.calls.append((name, args))
            if name == 'evaluate_script':
                return envelope({'url': 'https://example.test/'})
            return {'content': [{'type': 'text', 'text': 'success'}]}
        self.browser = Browser(Path(self.directory.name), rpc=rpc)
        self.browser.session = 'owner'
        self.browser.page = 7
        self.browser.checkpoint = {'state': 'opened'}

    def tearDown(self):
        self.directory.cleanup()

    def test_open_preserves_visibility_without_replaying_uncertain_tab_creation(self):
        for hidden in (False, True):
            with self.subTest(hidden=hidden):
                created = []
                def rpc(name, args):
                    if name == 'list_pages':  # No spare blank tab: a new tab is needed.
                        return {'content': [{'type': 'text', 'text': '## Pages\n1: https://person.test/'}]}
                    created.append(name)
                    raise TimeoutError('lost reply')
                browser = Browser(Path(self.directory.name), rpc=rpc)
                browser.chrome = Mock(owner={'pid': 123})
                browser.chrome.process_gone.return_value = False
                browser.chrome.visibility.return_value = hidden
                with self.assertRaises(TimeoutError):
                    browser.open('https://example.test/')
                self.assertEqual(created, ['new_page'])
                self.assertTrue(browser.failed)
                self.assertEqual(browser.chrome.visibility.call_count, 2 if hidden else 1)
                if hidden:
                    browser.chrome.visibility.assert_called_with({'pid': 123}, hide=True)
                with self.assertRaises(Rejected):
                    browser.open('https://example.test/')
                self.assertEqual(created, ['new_page'])

    def test_close_waits_for_inventory_without_replaying_action(self):
        # A spare blank tab already exists, so the task tab is closed.
        inventories = iter(['## Pages\n1: about:blank\n7: https://example.test/',
                            '## Pages\n1: about:blank\n7: https://example.test/', '## Pages\n1: about:blank'])
        def rpc(name, args):
            self.calls.append((name, args))
            return {'content': [{'type': 'text', 'text': next(inventories) if name == 'list_pages' else 'closed'}]}
        self.browser.injected = rpc
        self.assertEqual(self.browser.close_session('owner'), {'closed': True})
        self.assertEqual([n for n, _ in self.calls].count('close_page'), 1)
        self.assertEqual([n for n, _ in self.calls].count('list_pages'), 3)
        self.assertIsNone(self.browser.session)

    def test_last_task_tab_is_released_as_blank_and_reused_by_the_next_open(self):
        pages = {7: 'https://example.test/'}
        def rpc(name, args):
            self.calls.append((name, args))
            if name == 'list_pages':
                return {'content': [{'type': 'text', 'text': '## Pages\n' + '\n'.join(f'{k}: {v}' for k, v in sorted(pages.items()))}]}
            if name == 'navigate_page':
                pages[args['pageId']] = args['url']
                return {'content': [{'type': 'text', 'text': 'ok'}]}
            if name == 'new_page':
                raise AssertionError('a spare tab must be reused')
            return envelope({'url': 'https://example.test/', 'readyState': 'complete'})
        self.browser.injected = rpc
        self.assertEqual(self.browser.close_session('owner'), {'closed': True})
        self.assertEqual(pages, {7: 'about:blank'})
        self.assertNotIn('close_page', [n for n, _ in self.calls])
        self.browser.chrome = Mock(owner=None)
        self.browser.chrome.process_gone.return_value = False
        opened = self.browser.open('https://example.test/')
        self.assertEqual(opened['pageId'], 7)
        self.assertEqual(pages, {7: 'https://example.test/'})

    def test_close_also_closes_tabs_sites_opened_from_the_task_tab(self):
        owned, popup, nested, person = 'A' * 32, 'B' * 32, 'C' * 32, 'D' * 32
        page = Mock()
        page.__enter__ = Mock(return_value=page)
        page.send.return_value = {'targetInfos': [
            {'targetId': owned, 'type': 'page'},
            {'targetId': nested, 'type': 'page', 'openerId': popup},
            {'targetId': popup, 'type': 'page', 'openerId': owned},
            {'targetId': person, 'type': 'page'},
            {'targetId': 'E' * 32, 'type': 'service_worker', 'openerId': owned}]}
        self.browser.page_session_factory = lambda: page
        self.browser.checkpoint = {'state': 'opened', 'targetId': owned}
        chrome = self.browser.chrome = Mock(owner={'pid': 123})
        chrome.process_gone.return_value = False
        chrome.page_targets.side_effect = [{nested: 'https://ats.test/', person: 'https://linkedin.test/'},
                                           {person: 'https://linkedin.test/'}]
        self.browser.injected = lambda name, args: {'content': [{'type': 'text', 'text': '## Pages\n1: about:blank' if name == 'list_pages' else 'closed'}]}
        self.assertEqual(self.browser.close_session('owner'), {'closed': True, 'siteTabsClosed': 2})
        self.assertEqual(sorted(c.args[1] for c in chrome.close_target.call_args_list), [popup, nested])
        record = json.loads((self.browser.records / 'owner.json').read_text())
        self.assertEqual((record['state'], record['siteTabs'], record['siteTabsClosed']), ('closed', [popup, nested], 2))
        # An unconfirmed close is reported, never resent.
        self.browser.session, self.browser.page = 'owner', 7
        self.browser.checkpoint = {'state': 'opened', 'targetId': owned}
        chrome.reset_mock()
        chrome.page_targets.side_effect = None
        chrome.page_targets.return_value = {popup: 'https://ats.test/'}
        self.assertEqual(self.browser.close_session('owner', confirmation_timeout=0),
                         {'closed': True, 'siteTabsClosed': 1, 'siteTabsUnconfirmed': 1})
        self.assertEqual(chrome.close_target.call_count, 2)
        # Without the opener inventory nothing beyond the task tab is touched.
        self.browser.session, self.browser.page = 'owner', 7
        self.browser.checkpoint = {'state': 'opened', 'targetId': owned}
        chrome.reset_mock()
        page.send.side_effect = server.CDPTransportError('lost')
        self.assertEqual(self.browser.close_session('owner'), {'closed': True})
        chrome.close_target.assert_not_called()

    def test_kept_reason_names_hosts_and_never_blames_another_chat(self):
        browser = Browser(Path(self.directory.name), rpc=Mock())
        browser.chrome = Mock(owner={'pid': 123})
        server.save(browser.records / 'old.json', {'session': 'old', 'targetId': 'C' * 32, 'state': 'disconnected'})
        browser.chrome.page_targets.return_value = {
            'A' * 32: 'about:blank', 'B' * 32: 'https://www.pracuj.pl/praca/x?token=secret', 'C' * 32: 'https://linkedin.test/feed/'}
        kept = browser.kept_reason()
        self.assertEqual(kept['keptReason'], 'other_tabs')
        self.assertEqual(kept['keptTabs'], [{'host': 'www.pracuj.pl', 'openedBy': 'unknown'}, {'host': 'linkedin.test', 'openedBy': 'task'}])
        self.assertNotIn('secret', json.dumps(kept))
        self.assertEqual(browser.kept_reason(other_task=True)['keptReason'], 'other_task')
        browser.chrome.page_targets.return_value = None
        self.assertEqual(browser.kept_reason()['keptReason'], 'state_unknown')
        browser.chrome.close_target.assert_not_called()
        browser.chrome.graceful_close.assert_not_called()

    def test_close_also_closes_dead_tabs_of_earlier_connections(self):
        server.save(self.browser.records / ('a' * 32 + '.json'), {'session': 'a' * 32, 'state': 'disconnected',
                                                                  'outcomeUnknown': False, 'targetId': 'A' * 32})
        chrome = self.browser.chrome = Mock(owner={'pid': 123})
        chrome.process_gone.return_value = False
        chrome.page_targets.side_effect = [{'A' * 32: 'https://dead.test/'}, {'A' * 32: 'https://dead.test/'}, {}]
        self.browser.injected = lambda name, args: {'content': [{'type': 'text', 'text': '## Pages\n1: about:blank'}]}
        self.assertEqual(self.browser.close_session('owner'), {'closed': True})
        chrome.close_target.assert_called_once_with({'pid': 123}, 'A' * 32)
        self.assertEqual(chrome.page_targets.call_count, 3)  # Waited until Chrome dropped the tab.

    def chrome_to_quit(self, gone):
        chrome = self.browser.chrome = Mock(owner={'pid': 123}, profile=Path(self.directory.name) / 'testing-profile')
        chrome.process_gone.side_effect = gone
        return chrome

    def test_close_browser_records_its_intent_then_quits_once(self):
        records, intent = self.browser.records, Path(self.directory.name) / 'manual-close.json'
        for name, state, unknown in (('a', 'navigated', False), ('b', 'disconnected', True)):
            server.save(records / (name * 32 + '.json'), {'session': name * 32, 'state': state, 'outcomeUnknown': unknown})
        chrome = self.chrome_to_quit([False, False, True])
        for arguments, shared, message in (({'session': 'other', 'closeBrowser': True}, False, 'session_not_owned'),
                                           ({'closeBrowser': True}, True, 'Another task'),
                                           ({'closeBrowser': 1}, False, 'invalid_arguments'),
                                           ({}, False, 'closeBrowser=true')):
            with self.subTest(arguments=arguments), self.assertRaisesRegex(Rejected, message):
                chrome.process_gone.side_effect = [False]
                dispatch(self.browser, 'browser_close', arguments, shared=shared)
        chrome.graceful_close.assert_not_called()
        self.assertFalse(intent.exists())
        chrome.process_gone.side_effect = [False, False, True]
        chrome.graceful_close.side_effect = lambda owner: self.assertEqual(json.loads(intent.read_text()), owner)
        self.assertEqual(dispatch(self.browser, 'browser_close', {'session': 'owner', 'closeBrowser': True}),
                         {'closed': True, 'browserQuit': 'quit'})
        chrome.graceful_close.assert_called_once_with({'pid': 123})
        self.assertEqual((self.browser.session, self.browser.chrome, self.calls), (None, None, []))
        self.assertEqual([json.loads((records / (n + '.json')).read_text())['state'] for n in ('owner', 'a' * 32, 'b' * 32)],
                         ['closed', 'closed', 'disconnected'])

    def test_unconfirmed_close_browser_is_never_resent(self):
        chrome = self.chrome_to_quit(None)
        chrome.process_gone.return_value = False
        with self.assertRaisesRegex(Rejected, 'did not exit'):
            self.browser.close_browser(seconds=0)
        self.assertTrue(self.browser.failed)
        # The recovery path only waits for the exit of the same Chrome.
        with self.assertRaisesRegex(Rejected, 'did not exit'):
            self.browser.close_after_failure('owner', seconds=0)
        # Nor does a new connection of the chat send it again.
        self.browser.failed = False
        with self.assertRaisesRegex(Rejected, 'already requested'):
            self.browser.close_browser()
        chrome.graceful_close.assert_called_once()
        self.browser.failed = True
        chrome.process_gone.side_effect = [False, True]
        self.assertEqual(dispatch(self.browser, 'browser_close', {})['browserQuit'], 'quit')
        chrome.graceful_close.assert_called_once()

    def test_close_browser_refused_before_sending_leaves_the_task_usable(self):
        chrome = self.chrome_to_quit([False])
        chrome.graceful_close.side_effect = server.ChromeLaunchError('not verified')
        with self.assertRaisesRegex(Rejected, 'not verified'):
            self.browser.close_browser()
        self.assertEqual((self.browser.failed, self.browser.session), (False, 'owner'))
        self.assertFalse((Path(self.directory.name) / 'manual-close.json').exists())

    def test_close_browser_without_chrome_never_launches_one(self):
        with patch.object(server.ChromeHost, 'ensure', side_effect=AssertionError('launch')):
            self.assertEqual(dispatch(self.browser, 'browser_close', {'closeBrowser': True}), {'closed': True, 'browserQuit': 'none'})
        self.assertIsNone(self.browser.session)

    def test_idle_chrome_quits_once_only_when_blank_tabs_remain(self):
        owner = {'pid': 123}
        for targets, gone, expected in [
                ({'A' * 32: 'about:blank'}, [True, True], 'quit'),
                ({}, [False, True, True], 'quit'),
                ({'A' * 32: 'about:blank', 'B' * 32: 'https://indeed.test/'}, [True], 'kept'),
                (None, [True], 'kept'),
                ({'A' * 32: 'about:blank'}, [False] * 1000, 'quit_unconfirmed')]:
            with self.subTest(targets=targets, expected=expected):
                browser = Browser(Path(self.directory.name), rpc=Mock())
                chrome = browser.chrome = Mock(owner=owner)
                chrome.page_targets.return_value = targets
                chrome.process_gone.side_effect = gone
                self.assertEqual(browser.quit_idle_chrome(seconds=0.3), expected)
                self.assertEqual(chrome.graceful_close.call_count, 0 if expected == 'kept' else 1)
                if expected == 'quit':
                    self.assertIsNone(browser.chrome)
        # A live task tab, a failed executor or an unverified close never sends a second close.
        browser = Browser(Path(self.directory.name), rpc=Mock())
        browser.chrome = Mock(owner=owner)
        browser.chrome.page_targets.return_value = {}
        browser.session = 'owner'
        self.assertEqual(browser.quit_idle_chrome(), 'kept')
        browser.session, browser.failed = None, True
        self.assertEqual(browser.quit_idle_chrome(), 'kept')
        browser.failed = False
        browser.chrome.graceful_close.side_effect = server.Rejected('not verified')
        self.assertEqual(browser.quit_idle_chrome(), 'quit_unconfirmed')
        browser.chrome.process_gone.assert_not_called()
        browser.chrome.graceful_close.assert_called_once()

    def test_unconfirmed_close_stops_executor_without_replay(self):
        def rpc(name, args):
            self.calls.append((name, args))
            return {'content': [{'type': 'text', 'text': '## Pages\n7: https://example.test/'}]}
        self.browser.injected = rpc
        with self.assertRaisesRegex(Rejected, 'owned_page_close_not_confirmed'):
            self.browser.close_session('owner', confirmation_timeout=0)
        self.assertEqual(self.browser.checkpoint['state'], 'close_uncertain')
        with self.assertRaises(Rejected):
            self.browser.close_session('owner')
        # The last tab is released to about:blank, once; the uncertain release is never replayed.
        self.assertEqual([a.get('url') for n, a in self.calls if n == 'navigate_page'], ['about:blank'])

    def test_close_rejects_unconfirmed_inventory(self):
        with self.assertRaisesRegex(Rejected, 'page_inventory_not_confirmed'):
            self.browser.close_session('owner')
        self.assertTrue(self.browser.failed)
        self.assertEqual(self.browser.checkpoint['state'], 'close_uncertain')

    def test_scope_and_url_mismatch_prevent_dispatch(self):
        for token, url in [('other', 'https://example.test/'), ('owner', 'https://elsewhere.test/')]:
            with self.assertRaises(Rejected):
                self.browser.action(token, 'operation-01', url, 'click', {'uid': '1_1'})
        self.assertFalse(any(n == 'click' for n, _ in self.calls))
        with self.assertRaises(Rejected):
            self.browser.action('owner', 'operation-01', 'https://example.test/', 'click', {'pageId': 8})

    def test_action_id_is_durable_and_cannot_replay_after_restart(self):
        answer = self.browser.action('owner', 'operation-01', 'https://example.test/', 'click', {'uid': '1_1'})
        self.assertEqual(answer['verification'], 'required')
        original = self.browser.injected
        self.browser = Browser(Path(self.directory.name), rpc=original)
        self.browser.session, self.browser.page = 'owner', 7
        with self.assertRaises(Rejected):
            self.browser.action('owner', 'operation-01', 'https://example.test/', 'click', {'uid': '1_1'})
        self.assertEqual(sum(n == 'click' for n, _ in self.calls), 1)
        self.assertTrue(all(a.get('pageId') == 7 for n, a in self.calls))

    def test_uncertain_dispatch_is_recorded_and_stops_future_calls(self):
        original = self.browser.injected

        def timeout(name, args):
            if name == 'click':
                record = Path(self.directory.name) / 'records/action-operation-02.json'
                self.assertEqual(json.loads(record.read_text())['state'], 'outcome_unknown')
                raise TimeoutError('lost response')
            return original(name, args)
        self.browser.injected = timeout
        with self.assertRaises(TimeoutError):
            self.browser.action('owner', 'operation-02', 'https://example.test/', 'click', {'uid': '1_1'})
        self.assertTrue(self.browser.failed)
        with self.assertRaises(Rejected):
            self.browser.native('click', {'uid': '1_1', 'pageId': 7})

    def test_missing_page_invalidates_token_without_rebinding(self):
        self.browser.injected = lambda *args: {'isError': True, 'content': [{'type': 'text', 'text': 'Error: No page found'}]}
        with self.assertRaises(Rejected):
            self.browser.evaluate('() => 1')
        self.assertIsNone(self.browser.session)
        self.assertEqual(json.loads((Path(self.directory.name) / 'records/owner.json').read_text())['reason'], 'owned_page_missing')
        with self.assertRaises(Rejected):
            self.browser.owner('owner')
        self.assertFalse(self.browser.failed)

    def test_exit_before_action_never_dispatches_or_replays(self):
        host, transport = Mock(), Mock()
        host.process_gone.return_value = True
        self.browser.chrome, self.browser.transport = host, transport
        with self.assertRaises(Rejected):
            self.browser.native('click', {'pageId': 7, 'uid': '1_1'})
        self.assertEqual(self.calls, [])
        transport.close.assert_called_once()
        self.assertIsNone(self.browser.session)
        self.assertIsNone(self.browser.transport)
        self.assertFalse(self.browser.failed)

    def test_explicit_open_after_exit_creates_new_task(self):
        self.browser.chrome = Mock()
        self.browser.chrome.process_gone.return_value = True
        def rpc(name, args):
            self.calls.append((name, args))
            if name == 'new_page':
                return {'content': [{'type': 'text', 'text': '9: ' + args['url']}]}
            return envelope({'url': 'https://example.test/', 'readyState': 'complete'})
        self.browser.injected = rpc
        opened = self.browser.open('https://example.test/')
        self.assertNotEqual(opened['session'], 'owner')
        self.assertEqual(opened['pageId'], 9)
        self.assertEqual([name for name, _ in self.calls], ['list_pages', 'new_page', 'navigate_page', 'evaluate_script'])

    def test_open_closes_only_verified_orphaned_tabs_once_and_records_new_target(self):
        browser = Browser(Path(self.directory.name))
        records = browser.records
        def record(name, **fields):
            server.save(records / name, {'session': name, 'pageId': 2, **fields})
        record('orphan.json', state='disconnected', outcomeUnknown=False, targetId='A' * 32)
        record('uncertain.json', state='disconnected', outcomeUnknown=True, targetId='B' * 32)
        record('live.json', state='navigated', targetId='C' * 32)
        record('gone.json', state='disconnected', outcomeUnknown=False, targetId='D' * 32)
        record('legacy.json', state='disconnected', outcomeUnknown=False)
        marker = []
        def rpc(name, args):
            if name == 'new_page':
                marker.append(args['url'])
                return {'content': [{'type': 'text', 'text': '9: ' + args['url']}]}
            return envelope({'url': 'https://example.test/', 'readyState': 'complete'})
        browser.injected = rpc
        browser.chrome = Mock(owner={'pid': 123})
        browser.chrome.process_gone.return_value = False
        browser.chrome.visibility.return_value = False
        browser.chrome.close_target.return_value = True
        browser.chrome.page_targets.side_effect = lambda owner: (
            {'A' * 32: 'https://framer.com/', 'B' * 32: 'https://x.test/', 'C' * 32: 'https://y.test/'}
            if not marker else {'E' * 32: marker[0], 'A' * 32: 'https://framer.com/'})
        opened = browser.open('https://example.test/')
        browser.chrome.close_target.assert_called_once_with({'pid': 123}, 'A' * 32)
        state = lambda name: json.loads((records / name).read_text())['state']
        self.assertEqual(state('orphan.json'), 'orphan_closed')
        self.assertEqual([state(n) for n in ('uncertain.json', 'live.json', 'gone.json', 'legacy.json')],
                         ['disconnected', 'navigated', 'disconnected', 'disconnected'])
        self.assertEqual(json.loads((records / (opened['session'] + '.json')).read_text())['targetId'], 'E' * 32)
        # A failed close is recorded and never retried by a later open.
        record('failing.json', state='disconnected', outcomeUnknown=False, targetId='F' * 32)
        browser.chrome.close_target.reset_mock(return_value=True)
        browser.chrome.close_target.return_value = False
        browser.chrome.page_targets.side_effect = lambda owner: {'F' * 32: 'https://framer.com/'}
        browser.session = browser.page = None
        browser.open('https://example.test/')
        browser.session = browser.page = None
        browser.open('https://example.test/')
        browser.chrome.close_target.assert_called_once_with({'pid': 123}, 'F' * 32)
        self.assertEqual(state('failing.json'), 'orphan_close_uncertain')

    def test_close_with_earlier_session_token_after_restart_closes_its_tab_once(self):
        # After a Claude restart the new connection owns no tab; the agent still holds the old token.
        browser = Browser(Path(self.directory.name), rpc=Mock(side_effect=AssertionError('no upstream call')))
        records = browser.records
        earlier, other, live, uncertain = 'a' * 32, 'b' * 32, 'c' * 32, 'd' * 32
        def record(token, **fields):
            server.save(records / (token + '.json'), {'session': token, 'pageId': 2, **fields})
        def state(token):
            return json.loads((records / (token + '.json')).read_text())['state']
        record(earlier, state='disconnected', outcomeUnknown=False, targetId='A' * 32)
        record(other, state='disconnected', outcomeUnknown=False, targetId='B' * 32)
        record(live, state='navigated', targetId='C' * 32)
        record(uncertain, state='disconnected', outcomeUnknown=True, targetId='D' * 32)
        chrome = browser.chrome = Mock(owner={'pid': 123})
        chrome.process_gone.return_value = False
        tabs = {k * 32: 'https://jobs.test/' for k in 'ABCD'}
        tabs['E' * 32] = 'about:blank'
        closing, reads = {}, []
        def close_target(owner, target):
            closing[target] = len(reads)
            return True
        def page_targets(owner):
            # Chrome accepts /json/close at once but lists the tab for a few more reads.
            reads.append(1)
            for target, at in list(closing.items()):
                if len(reads) - at > 3:
                    tabs.pop(target, None)
            return dict(tabs)
        chrome.close_target.side_effect = close_target
        chrome.page_targets.side_effect = page_targets
        # A live task of this chat, an unknown outcome and a malformed token keep the old answer.
        for token in (live, uncertain, '../' + earlier, 'e' * 32):
            with self.subTest(token=token), self.assertRaisesRegex(Rejected, 'session_not_owned'):
                dispatch(browser, 'browser_close', {'session': token})
        chrome.close_target.assert_not_called()
        result = dispatch(browser, 'browser_close', {'session': earlier})
        self.assertEqual(result, {'closed': True, 'earlierSession': True})
        self.assertEqual(sorted(c.args[1] for c in chrome.close_target.call_args_list), ['A' * 32, 'B' * 32])
        self.assertEqual([state(t) for t in (earlier, other, live, uncertain)],
                         ['orphan_closed', 'orphan_closed', 'navigated', 'disconnected'])
        # The close waited until Chrome removed both tabs, so the idle check sees what is left.
        self.assertEqual(sorted(tabs), ['C' * 32, 'D' * 32, 'E' * 32])
        # A second close of the same token sends nothing again; the executor may still quit an idle Chrome.
        result = dispatch(browser, 'browser_close', {'session': earlier})
        self.assertEqual(result, {'closed': True, 'earlierSession': True, 'alreadyClosed': True})
        self.assertEqual(chrome.close_target.call_count, 2)
        # Only blank tabs remain: the executor's follow-up quits the chat's Chrome.
        tabs.pop('C' * 32), tabs.pop('D' * 32)
        chrome.process_gone.return_value = True  # Confirmed exit after the one graceful close.
        self.assertEqual(browser.quit_idle_chrome(), 'quit')
        chrome.graceful_close.assert_called_once_with({'pid': 123})

    def test_closing_a_closed_session_again_rechecks_idle_chrome_without_touching_tabs(self):
        # The executor was killed before the scheduled quit: a repeated close lets it schedule another one.
        browser = Browser(Path(self.directory.name), rpc=Mock(side_effect=AssertionError('no upstream call')))
        closed, uncertain = 'a' * 32, 'b' * 32
        server.save(browser.records / (closed + '.json'), {'session': closed, 'state': 'closed', 'targetId': 'A' * 32})
        server.save(browser.records / (uncertain + '.json'), {'session': uncertain, 'state': 'closed', 'outcomeUnknown': True})
        chrome = browser.chrome = Mock(owner={'pid': 123})
        chrome.process_gone.return_value = False
        chrome.page_targets.return_value = {'A' * 32: 'about:blank'}
        self.assertEqual(dispatch(browser, 'browser_close', {'session': closed}),
                         {'closed': True, 'earlierSession': True, 'alreadyClosed': True})
        self.assertEqual(browser.quit_idle_chrome(check_only=True), 'idle')
        chrome.close_target.assert_not_called()
        with self.assertRaisesRegex(Rejected, 'session_not_owned'):
            dispatch(browser, 'browser_close', {'session': uncertain})

    def test_close_with_earlier_session_token_never_launches_chrome(self):
        browser = Browser(Path(self.directory.name), rpc=Mock(side_effect=AssertionError('no upstream call')))
        token = 'a' * 32
        server.save(browser.records / (token + '.json'), {'session': token, 'state': 'disconnected',
                                                          'outcomeUnknown': False, 'targetId': 'A' * 32})
        with patch.object(server.ChromeHost, 'ensure', side_effect=AssertionError('launch')):
            result = dispatch(browser, 'browser_close', {'session': token})
        self.assertEqual(result, {'closed': True, 'earlierSession': True, 'browserQuit': 'none'})
        self.assertEqual(json.loads((browser.records / (token + '.json')).read_text())['state'], 'orphan_browser_exited')
        # Chrome alive but its tabs cannot be inspected: nothing is closed and the record stays usable.
        server.save(browser.records / (token + '.json'), {'session': token, 'state': 'disconnected',
                                                          'outcomeUnknown': False, 'targetId': 'A' * 32})
        browser.chrome = Mock(owner={'pid': 123})
        browser.chrome.process_gone.return_value = False
        browser.chrome.page_targets.return_value = None
        with self.assertRaisesRegex(Rejected, 'Nothing was closed|Ничего не закрыто'):
            dispatch(browser, 'browser_close', {'session': token})
        browser.chrome.close_target.assert_not_called()
        self.assertEqual(json.loads((browser.records / (token + '.json')).read_text())['state'], 'disconnected')

    def test_explicit_open_detects_user_closed_tab_without_adopting_other_tab(self):
        def rpc(name, args):
            self.calls.append((name, args))
            if name == 'list_pages':
                return {'content': [{'type': 'text', 'text': '## Pages\n8: https://other.test/'}]}
            if name == 'new_page':
                return {'content': [{'type': 'text', 'text': '9: ' + args['url']}]}
            return envelope({'url': 'https://example.test/', 'readyState': 'complete'})
        self.browser.injected = rpc
        self.assertEqual(self.browser.open('https://example.test/')['pageId'], 9)
        self.assertFalse(any(args.get('pageId') == 8 for _, args in self.calls))

    def test_explicit_open_keeps_live_owned_tab_busy(self):
        self.browser.injected = lambda *args: {'content': [{'type': 'text', 'text': '## Pages\n7: https://example.test/'}]}
        with self.assertRaises(Rejected):
            self.browser.open('https://example.test/')
        self.assertEqual(self.browser.session, 'owner')

    def test_ambiguous_failure_is_cleared_only_by_confirmed_chrome_exit(self):
        self.browser.failed = True
        self.browser.session = None
        self.browser.chrome = Mock(owner={'pid': 123})
        self.browser.chrome.process_gone.return_value = False
        with self.assertRaisesRegex(Rejected, 'browser_close'):
            self.browser.open('https://example.test/')
        self.assertTrue(self.browser.failed)
        self.assertEqual(self.calls, [])
        # Chrome exited (user Cmd+Q or browser_close): a new session may start.
        self.browser.chrome.process_gone.return_value = True
        self.browser.injected = lambda name, args: {'content': [{'type': 'text', 'text': '9: ' + args['url'] if name == 'new_page' else 'ok'}]} if name != 'evaluate_script' else envelope({'url': 'https://example.test/', 'readyState': 'complete'})
        self.assertEqual(self.browser.open('https://example.test/')['pageId'], 9)
        self.assertFalse(self.browser.failed)

    def test_close_after_failure_quits_chrome_once_and_reenables_open(self):
        self.browser.failed = True
        self.browser.checkpoint = {'state': 'navigated', 'url': 'https://example.test/'}
        chrome = self.browser.chrome = Mock(owner={'pid': 123})
        chrome.process_gone.side_effect = [False, False, True]
        self.browser.stopped.wait = lambda seconds: False
        with self.assertRaises(Rejected):
            server.dispatch(self.browser, 'browser_close', {'session': 'other'})
        with self.assertRaisesRegex(Rejected, 'другая задача|another task'):
            server.dispatch(self.browser, 'browser_close', {'session': 'owner'}, shared=True)
        chrome.graceful_close.assert_not_called()
        self.assertTrue(self.browser.failed)
        result = server.dispatch(self.browser, 'browser_close', {'session': 'owner'})
        self.assertEqual((result['closed'], result['browserQuit'], result['outcomeUnknown']), (True, 'quit', True))
        chrome.graceful_close.assert_called_once_with({'pid': 123})
        self.assertFalse(self.browser.failed)
        self.assertIsNone(self.browser.session)
        self.assertIsNone(self.browser.chrome)
        self.assertEqual(self.calls, [])  # No upstream tool call on a browser whose state is unknown.
        record = json.loads((Path(self.directory.name) / 'records/owner.json').read_text())
        self.assertEqual((record['state'], record['outcomeUnknown']), ('closed', True))

    def test_close_after_failure_without_owned_tab_accepts_any_session(self):
        # browser_open itself ended with an unknown outcome: failed, no session, no checkpoint.
        browser = Browser(Path(self.directory.name), rpc=Mock(side_effect=TimeoutError('lost reply')))
        chrome = browser.chrome = Mock(owner={'pid': 123})
        chrome.process_gone.return_value = False
        with self.assertRaises(TimeoutError):
            browser.open('https://example.test/')
        self.assertTrue(browser.failed)
        self.assertIsNone(browser.session)
        with self.assertRaisesRegex(Rejected, 'any session value|любым значением session'):
            browser.open('https://example.test/')
        chrome.process_gone.side_effect = [False, True]
        browser.stopped.wait = lambda seconds: False
        result = dispatch(browser, 'browser_close', {'session': 'stale-token'})
        self.assertEqual((result['closed'], result['browserQuit'], result['outcomeUnknown']), (True, 'quit', True))
        chrome.graceful_close.assert_called_once_with({'pid': 123})
        self.assertFalse(browser.failed)
        self.assertIsNone(browser.chrome)
        self.assertEqual(list(Path(self.directory.name).glob('records/*.json')), [])  # Nothing to record without a session.

    def test_fenced_close_without_session_quits_chat_chrome_of_lost_connection(self):
        # browser_open hung and the agent aborted it: its token never arrived. The next
        # connection of this chat starts clean, owns no tab and only sees the fence.
        browser = Browser(Path(self.directory.name), rpc=Mock())
        chrome = Mock(owner={'pid': 123})
        chrome.process_gone.side_effect = [False, True]
        browser.attached_chrome = Mock(return_value=chrome)
        browser.stopped.wait = lambda seconds: False
        with self.assertRaisesRegex(Rejected, 'session_not_owned'):
            dispatch(browser, 'browser_close', {'session': ''})  # Without a fence: an earlier-session close.
        with self.assertRaisesRegex(Rejected, 'другая задача|another task'):
            dispatch(browser, 'browser_close', {'session': ''}, shared=True, fenced=True)
        chrome.graceful_close.assert_not_called()
        result = dispatch(browser, 'browser_close', {'session': ''}, fenced=True)
        self.assertEqual((result['closed'], result['browserQuit'], result['outcomeUnknown']), (True, 'quit', True))
        chrome.graceful_close.assert_called_once_with({'pid': 123})
        browser.injected.assert_not_called()
        self.assertIsNone(browser.chrome)
        # A live tab of this client still requires its own token, fence or not.
        browser.session, browser.page = 'owner', 7
        with self.assertRaisesRegex(Rejected, 'session_not_owned'):
            dispatch(browser, 'browser_close', {'session': ''}, fenced=True)

    def test_close_after_failure_verifies_the_address_of_a_chrome_without_one(self):
        # The record on disk has no browserPath: Chrome started, but its first request never finished.
        for stored, checks in ({'pid': 123}, 1), ({'pid': 123, 'browserPath': '/devtools/browser/x'}, 0):
            browser = Browser(Path(self.directory.name), rpc=Mock())
            browser.failed = True
            chrome = browser.chrome = Mock(owner=dict(stored))
            chrome.process_gone.side_effect = [False, True]
            chrome.endpoint.side_effect = lambda owner: owner.update(browserPath='/devtools/browser/x')
            result = dispatch(browser, 'browser_close', {'session': 'any'})
            self.assertEqual(result['browserQuit'], 'quit')
            self.assertEqual(chrome.endpoint.call_count, checks)
            chrome.graceful_close.assert_called_once_with({'pid': 123, 'browserPath': '/devtools/browser/x'})

    def test_close_after_failure_without_chrome_clears_failed_state(self):
        browser = Browser(Path(self.directory.name), rpc=Mock())
        browser.failed = True
        result = dispatch(browser, 'browser_close', {'session': 'any'})
        self.assertEqual((result['closed'], result['browserQuit']), (True, 'none'))
        self.assertFalse(browser.failed)
        browser.injected.assert_not_called()
        # An owned tab still requires its own token.
        browser.failed, browser.session, browser.page = True, 'owner', 7
        with self.assertRaisesRegex(Rejected, 'session_not_owned'):
            dispatch(browser, 'browser_close', {'session': 'other'})

    def test_close_after_failure_keeps_failed_state_when_exit_is_unconfirmed(self):
        self.browser.failed = True
        chrome = self.browser.chrome = Mock(owner={'pid': 123})
        chrome.process_gone.return_value = False
        self.browser.stopped.wait = lambda seconds: False
        with self.assertRaises(Rejected):
            self.browser.close_after_failure('owner', seconds=0.2)
        chrome.graceful_close.assert_called_once()
        self.assertTrue(self.browser.failed)
        self.assertEqual(self.browser.session, 'owner')
        chrome.graceful_close.side_effect = OSError('refused')
        chrome.graceful_close.reset_mock()
        with self.assertRaisesRegex(Rejected, 'refused'):
            self.browser.close_after_failure('owner', seconds=0.2)
        self.assertTrue(self.browser.failed)

    def test_page_session_reuses_verified_cdp_and_refuses_changed_pid_or_birth(self):
        target = 'A' * 32
        self.browser.checkpoint = {'targetId': target}
        chrome = Mock()
        chrome.owner = {'port': 9222, 'pid': 1001, 'birth': 'Sun Dec 20 11:00:00 2026'}
        chrome.page_targets.return_value = {target: 'https://example.test/'}
        self.browser.chrome = chrome
        created = []

        class FakePageSession:
            def __init__(self, port, target_id, persistent=True):
                self.port = port
                self.target = target_id
                self.persistent = persistent
                self.socket = object()
                self.closed = False
                created.append(self)

            def shutdown(self):
                self.closed = True
                self.socket = None

        with patch('server.PageSession', FakePageSession):
            # First call verifies page_targets and creates a persistent PageSession.
            first = self.browser.page_session()
            self.assertEqual(chrome.page_targets.call_count, 1)
            self.assertEqual(len(created), 1)

            # Second call with identical (port, target, pid, birth) reuses cached CDP without page_targets.
            second = self.browser.page_session()
            self.assertIs(second, first)
            self.assertEqual(chrome.page_targets.call_count, 1)

            # Negative test: changed listener PID refuses cached CDP and re-verifies page_targets.
            chrome.owner = {'port': 9222, 'pid': 2002, 'birth': 'Sun Dec 20 11:00:00 2026'}
            third = self.browser.page_session()
            self.assertIsNot(third, first)
            self.assertTrue(first.closed)
            self.assertEqual(chrome.page_targets.call_count, 2)

            # Negative test: changed listener lstart (birth) refuses cached CDP; failed page_targets fails closed.
            chrome.owner = {'port': 9222, 'pid': 2002, 'birth': 'Sun Dec 20 12:34:56 2026'}
            chrome.page_targets.return_value = None
            with self.assertRaises(Rejected):
                self.browser.page_session()
            self.assertEqual(chrome.page_targets.call_count, 3)

            # Negative test: target switch refuses cached CDP and opens new PageSession.
            chrome.owner = {'port': 9222, 'pid': 2002, 'birth': 'Sun Dec 20 11:00:00 2026'}
            other_target = 'B' * 32
            self.browser.checkpoint = {'targetId': other_target}
            chrome.page_targets.return_value = {other_target: 'https://example.test/next'}
            fourth = self.browser.page_session()
            self.assertIsNot(fourth, third)
            self.assertTrue(third.closed)
            self.assertEqual(fourth.target, other_target)
            self.assertEqual(chrome.page_targets.call_count, 4)

    def observation(self, cards, **extra):
        return {'url': 'https://example.test/', 'cards': cards, 'placeholders': len(cards),
                'truncated': False, 'bottom': True, 'scroll': {'top': 0, 'height': 50, 'total': 50},
                'loading': False, 'empty': False, 'readyState': 'complete', 'next': 'unknown',
                'visibility': 'visible', **extra}

    def test_loading_shell_and_blank_placeholders_are_partial(self):
        for observation in [self.observation([]), self.observation([{'id': '1', 'title': ''}]),
                            self.observation([{'id': '1', 'title': 'Card'}], loading=True)]:
            self.browser.read_cards = lambda *_, **kwargs: observation
            result = self.browser.cards('owner', {'card': '.card'}, 1)
            self.assertFalse(result['complete'])

    def test_cards_reach_the_page_through_the_real_reader(self):
        def rpc(name, args):
            self.calls.append((name, args))
            return envelope(self.observation([{'id': '1', 'title': 'Card'}])) if name == 'evaluate_script' else {'content': []}
        self.browser.injected = rpc
        result = self.browser.cards('owner', {'card': '.card'}, 3)
        self.assertTrue(result['complete'], result)
        self.assertEqual(result['cards'][0]['title'], 'Card')
        self.assertIn('.card', next(args['function'] for name, args in self.calls if name == 'evaluate_script'))

    def test_delayed_card_metadata_is_not_lost(self):
        observations = [self.observation([{'id': '1', 'title': ''}]),
                        self.observation([{'id': '1', 'title': 'Loaded'}])]
        self.browser.read_cards = lambda *_, **kwargs: observations.pop(0) if len(observations) > 1 else observations[0]
        result = self.browser.cards('owner', {'card': '.card'}, 2)
        self.assertTrue(result['complete'])
        self.assertEqual(result['cards'][0]['title'], 'Loaded')
        saved = json.loads((Path(self.directory.name) / 'records/owner.json').read_text())
        self.assertEqual(saved['state'], 'page_complete')

    def test_explicit_empty_and_truncation_have_distinct_results(self):
        self.browser.read_cards = lambda *_, **kwargs: self.observation([], empty=True)
        self.assertEqual(self.browser.cards('owner', {'card': '.card'}, 1)['reason'], 'explicit_empty')
        self.browser.read_cards = lambda *_, **kwargs: self.observation([{'id': '1', 'title': 'Card'}], truncated=True)
        self.assertFalse(self.browser.cards('owner', {'card': '.card'}, 1)['complete'])

    def test_pagination_noop_clicks_once_and_returns_partial(self):
        self.browser.read_cards = lambda *_, **kwargs: self.observation([{'id': '1', 'title': 'Card'}])
        self.browser.cards('owner', {'card': '.card'}, 1)
        result = self.browser.next('owner', 'next-page-01', 'https://example.test/', '1_5', {'card': '.card'}, 1)
        self.assertFalse(result['complete'])
        self.assertEqual(result['reason'], 'page_transition_not_observed')
        self.assertEqual(sum(n == 'click' for n, _ in self.calls), 1)

    def test_virtualized_subset_is_not_a_new_page(self):
        self.browser.read_cards = lambda *_, **kwargs: self.observation([{'id': '1', 'title': 'Old card'}])
        result = self.browser.cards('owner', {'card': '.card'}, 1, baseline=['1', '2'])
        self.assertFalse(result['complete'])
        self.assertEqual(result['reason'], 'page_transition_not_observed')

    def test_static_count_skips_scroll_only_with_hydrated_unique_cards(self):
        calls = []
        card = {'id': '1', 'title': 'Loaded', 'company': 'Employer'}
        def read(*args, **kwargs):
            calls.append(kwargs.get('advance'))
            return self.observation([card], bottom=False)
        self.browser.read_cards = read
        result = self.browser.cards('owner', {'card': '.card', 'company': '.company'}, 1, expected_cards=1)
        self.assertTrue(result['complete'])
        self.assertEqual(result['reason'], 'stable_expected_cards')
        self.assertNotIn(True, calls)
        for rows in [[{**card, 'company': ''}], [card, card]]:
            calls.clear()
            def partial(*args, **kwargs):
                calls.append(kwargs.get('advance'))
                return self.observation(rows, bottom=False)
            self.browser.read_cards = partial
            result = self.browser.cards('owner', {'card': '.card', 'company': '.company'}, 1, expected_cards=1)
            self.assertFalse(result['complete'])
            self.assertIn(True, calls)

    def test_static_mode_scrolls_while_loading_or_link_is_unhydrated(self):
        for extra, card in [({'loading': True}, {'id': '1', 'title': 'Card', 'url': 'https://example.test/job'}),
                            ({}, {'id': '1', 'title': 'Card', 'url': ''})]:
            advances = []
            def read(*args, **kwargs):
                advances.append(kwargs.get('advance'))
                return self.observation([card], bottom=False, **extra)
            self.browser.read_cards = read
            result = self.browser.cards('owner', {'card': '.card', 'link': 'a'}, 1, expected_cards=1)
            self.assertFalse(result['complete'])
            self.assertIn(True, advances)

    def test_static_count_mismatch_uses_bottom_and_count_is_validated(self):
        self.browser.read_cards = lambda *_, **kw: self.observation([{'id': '1', 'title': 'Loaded'}])
        result = self.browser.cards('owner', {'card': '.card'}, 1, expected_cards=20)
        self.assertEqual(result['reason'], 'stable_page_bottom')
        for count in [True, 0, 501, '20']:
            with self.assertRaises(Rejected):
                self.browser.cards('owner', {'card': '.card'}, 1, expected_cards=count)

    def test_next_token_revalidates_link_and_preserves_single_dispatch(self):
        link = {'url': 'https://example.test/?page=2', 'text': 'Next'}
        config = {'card': '.card', 'next': 'a.next'}
        self.browser.read_cards = lambda *_, **kw: self.observation([{'id': '1', 'title': 'Card'}], nextLink=link)
        first = self.browser.cards('owner', config, 1)
        result = dispatch(self.browser, 'browser_next', {'session': 'owner', 'actionID': 'link-next-01',
            'expectedURL': 'https://example.test/', 'nextToken': first['nextToken'], 'selectors': config, 'timeout': 1})
        self.assertFalse(result['complete'])
        self.assertEqual(sum(n == 'navigate_page' for n, _ in self.calls), 1)
        self.assertFalse(any(n == 'take_snapshot' for n, _ in self.calls))
        with self.assertRaises(Rejected):
            self.browser.next('owner', 'link-next-02', 'https://example.test/', None, config, 1, first['nextToken'])

    def test_changed_link_and_wrong_token_never_navigate(self):
        config = {'card': '.card', 'next': 'a.next'}
        link = {'url': 'https://example.test/?page=2', 'text': 'Next'}
        self.browser.read_cards = lambda *_, **kw: self.observation([{'id': '1', 'title': 'Card'}], nextLink=link)
        first = self.browser.cards('owner', config, 1)
        with self.assertRaises(Rejected):
            self.browser.next('owner', 'link-next-01', 'https://example.test/', None, config, 1, 'wrong')
        link['url'] = 'https://example.test/?page=3'
        # The checkpoint owns a separate serialized observation, as in real Chrome.
        self.browser.checkpoint['nextLink'] = {'url': 'https://example.test/?page=2', 'text': 'Next'}
        with self.assertRaises(Rejected):
            self.browser.next('owner', 'link-next-01', 'https://example.test/', None, config, 1, first['nextToken'])
        self.assertFalse(any(n == 'navigate_page' for n, _ in self.calls))

    def test_untrusted_arguments_do_not_escape_allowlist(self):
        with self.assertRaises(Rejected):
            dispatch(self.browser, 'evaluate_script', {'function': 'evil()'})
        with self.assertRaises(Rejected):
            dispatch(self.browser, 'browser_snapshot', {'session': 'owner', 'pageId': 1})
        with self.assertRaises(Rejected):
            dispatch(self.browser, 'browser_open', {'url': 'javascript:alert(1)'})
        self.assertFalse(self.calls)

    def test_tool_copy_exists_in_both_languages(self):
        catalogs = []
        for language in ('ru', 'en'):
            server.LANGUAGE = language
            catalogs.append(server.catalog())
        self.assertEqual([x['name'] for x in catalogs[0]], [x['name'] for x in catalogs[1]])
        self.assertTrue(all(a['description'] != b['description'] for a, b in zip(*catalogs)))

    def test_navigate_page_defaults_type_url_when_url_present(self):
        result = dispatch(self.browser, 'browser_action', {
            'session': 'owner', 'actionID': 'nav-default-01',
            'expectedURL': 'https://example.test/', 'name': 'navigate_page',
            'arguments': {'url': 'https://example.test/next'},
        })
        self.assertTrue(result['nativeSuccess'])
        nav_calls = [args for name, args in self.calls if name == 'navigate_page']
        self.assertEqual(len(nav_calls), 1)
        self.assertEqual(nav_calls[0]['type'], 'url')
        self.assertEqual(nav_calls[0]['url'], 'https://example.test/next')
        with self.assertRaises(Rejected):
            dispatch(self.browser, 'browser_action', {
                'session': 'owner', 'actionID': 'nav-missing-02',
                'expectedURL': 'https://example.test/', 'name': 'navigate_page',
                'arguments': {},
            })

    def test_navigate_page_reload_needs_no_url_and_accepts_a_short_action_id(self):
        def navigate(action_id, **arguments):
            return dispatch(self.browser, 'browser_action', {
                'session': 'owner', 'actionID': action_id, 'expectedURL': 'https://example.test/',
                'name': 'navigate_page', 'arguments': arguments})
        self.assertEqual(navigate('nav-1', type='reload')['actionID'], 'nav-1')
        for arguments in ({'type': 'back'}, {'type': 'url'}, {'type': 'reload', 'url': 'file:///etc/hosts'}, {'type': ['url']}):
            with self.assertRaises(Rejected):
                navigate('nav-2', **arguments)
        for action_id in ('', 'x' * 101, '../x', 'a b'):
            with self.assertRaisesRegex(Rejected, 'invalid_action_id'):
                navigate(action_id, type='reload')
        self.assertEqual([a for n, a in self.calls if n == 'navigate_page'], [{'type': 'reload', 'pageId': 7}])

    def test_verify_accepts_a_selector_alone_and_validates_given_conditions(self):
        page = {'url': 'https://example.test/', 'found': True, 'visible': True, 'text': 'Saved'}
        self.browser.injected = lambda *_: envelope(page)

        def verify(**conditions):
            return dispatch(self.browser, 'browser_verify', {'session': 'owner', 'selector': '#done', 'timeout': 1, **conditions})
        self.assertTrue(verify()['verified'])
        self.assertTrue(verify(text='Saved', url='https://example.test/')['verified'])
        for conditions in ({'text': ''}, {'text': 'x' * 2001}, {'text': 1}, {'url': ''}, {'url': 1}):
            with self.assertRaisesRegex(Rejected, 'invalid_postcondition'):
                verify(**conditions)
        self.browser.stopped.wait = lambda _: time.sleep(0.25)
        page['visible'] = False
        self.assertFalse(verify()['verified'])

    def test_catalog_matches_action_id_and_batch_rules(self):
        tools = {t['name']: t['inputSchema']['properties'] for t in server.catalog()}
        for name in ('browser_action', 'browser_next', 'browser_input', 'browser_eval'):
            self.assertEqual(tools[name]['actionID'], {'type': 'string', 'minLength': 1, 'maxLength': 100, 'pattern': '^[a-zA-Z0-9_-]{1,100}$'})
        steps = tools['browser_input']['steps']
        self.assertEqual((steps['minItems'], steps['maxItems'], steps['items']['additionalProperties']), (1, 15, False))
        self.assertEqual(set(steps['items']['properties']['action']['enum']), {'click', 'double_click', 'type', 'key', 'select'})
        self.assertIn('batch', tools['browser_input']['action']['enum'])


class TransportTests(unittest.TestCase):
    def test_install_verification_rejects_changed_and_extra_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / 'package'
            package.mkdir()
            payload = package / 'file.js'
            payload.write_text('original')
            with tarfile.open(root / 'upstream.tgz', 'w:gz') as archive:
                archive.add(payload, arcname='package/file.js')
            checksum = base64.b64encode(hashlib.sha512((root / 'upstream.tgz').read_bytes()).digest()).decode()
            with patch.dict(install.LOCK, {'sha512': checksum}):
                install.verify(root)
                payload.write_text('changed')
                with self.assertRaises(ValueError):
                    install.verify(root)
                payload.write_text('original')
                (package / 'extra.js').write_text('extra')
                with self.assertRaises(ValueError):
                    install.verify(root)

    def test_packaged_server_handshake_and_unknown_request(self):
        with tempfile.TemporaryDirectory() as directory:
            command = [sys.executable, str(Path(server.__file__)), '--root', directory, '--language', 'ru']
            transport = StdioRPC(command).start()
            try:
                info = transport.initialize_mcp(expected_server_version=server.VERSION)
                self.assertIn('browser_cards', info['tools'])
                self.assertIn('browser_next', info['tools'])
                self.assertFalse((Path(directory) / 'profile').exists())
                # A stale/other task cancellation cannot terminate this executor.
                transport.notify('notifications/cancelled', {'requestId': 'already-completed'})
                with self.assertRaises(TransportError):
                    transport.rpc('sampling/createMessage', {}, 'unsupported', time.monotonic_ns() + 1_000_000_000)
                result = transport.rpc('ping', {}, 'ping', time.monotonic_ns() + 1_000_000_000)
                self.assertEqual(result, {})
            finally:
                transport.close()

    def test_timeout_latches_transport_and_does_not_replay(self):
        code = 'import sys,time; sys.stdin.readline(); time.sleep(5)'
        transport = StdioRPC([sys.executable, '-c', code]).start()
        try:
            with self.assertRaises(TimeoutError):
                transport.rpc('tools/call', {}, '1', time.monotonic_ns() + 100_000_000)
            with self.assertRaises(TransportError):
                transport.rpc('tools/call', {}, '2', time.monotonic_ns() + 100_000_000)
        finally:
            transport.close(grace_seconds=0.1)

    def test_unknown_upstream_request_fails_closed(self):
        code = 'import sys,json,time; sys.stdin.readline(); print(json.dumps({"jsonrpc":"2.0","id":"request","method":"sampling/createMessage"}),flush=True); sys.stdin.readline(); time.sleep(1)'
        transport = StdioRPC([sys.executable, '-c', code]).start()
        try:
            with self.assertRaises(TransportError):
                transport.rpc('initialize', {}, '1', time.monotonic_ns() + 1_000_000_000)
            self.assertEqual(transport.denied_server_messages[0]['method'], 'sampling/createMessage')
        finally:
            transport.close(grace_seconds=0.1)


if __name__ == '__main__':
    unittest.main()
