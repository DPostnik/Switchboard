"""Parked tabs: ownership, Done, and closing only the parked tab. No real Chrome is used."""
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch

sys.dont_write_bytecode = True
RUNTIME = Path(os.environ.get('BROWSER_RUNTIME_UNDER_TEST', Path(__file__).resolve().parents[2] / 'BrowserRuntime')).resolve()
if str(RUNTIME) not in sys.path:
    sys.path.insert(0, str(RUNTIME))
import assist
import broker
from chrome_host import ChromeHost
import server
from server import Browser, Rejected, dispatch

FORM = 'https://jobs.test/apply'
OWNER = {'pid': 123, 'port': 9222, 'birth': 'now'}


class Chrome:
    """Pages of one fake Chrome, seen by both the DevTools MCP fake (page IDs) and the CDP fake (target IDs)."""
    def __init__(self):
        self.pages = {}  # page ID -> [target ID, url, mark]
        self.closed = []
        self.count = 0
        self.on_list = None

    def add(self, url):
        self.count += 1
        self.pages[self.count] = [format(self.count, '032X'), url, None]
        return self.count

    def rpc(self, name, args):
        page = self.pages.get(args.get('pageId'))
        text = 'ok'
        if name == 'new_page':
            number = self.add(args['url'])
            text = str(number) + ': ' + args['url']
        elif name == 'navigate_page':
            page[1] = args['url']
        elif name == 'close_page':
            del self.pages[args['pageId']]
        elif name == 'list_pages':
            # Upstream 1.10.1 (`McpResponse.ts`): a page with a title is listed as "Title (address)".
            if self.on_list:
                self.on_list()
            text = '## Pages\n' + '\n'.join(
                str(n) + ': ' + (p[1] if p[1].startswith('about:') else 'Apply (now) (' + p[1] + ')') + (' [selected]' if n == 1 else '')
                for n, p in self.pages.items())
        elif name == 'evaluate_script':
            value = {'mark': page[2]} if 'parked' in args['function'] else {'url': page[1], 'readyState': 'complete'}
            text = '```json\n' + json.dumps(value) + '\n```'
        return {'content': [{'type': 'text', 'text': text}]}

    def targets(self, *_):
        return {target: url for target, url, _ in self.pages.values()}

    def close(self, _, target):
        self.closed.append(target)
        self.pages = {n: p for n, p in self.pages.items() if p[0] != target}
        return True

    def cdp(self, browser):
        page = Mock(page_enabled=True, events=[])
        page.__enter__ = Mock(return_value=page)
        page.poll.return_value = None

        def send(method, params=None, **_):
            if method == 'Runtime.evaluate' and 'parked' in params['expression']:
                own = next(p for p in self.pages.values() if p[0] == browser.checkpoint['targetId'])
                own[2] = None if params['expression'].startswith('delete') else json.loads(params['expression'].split(' = ')[1])
            return {'targetInfos': []}
        page.send.side_effect = send
        return page


class AssistTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve() / 'environments' / 'a0000000-0000-4000-8000-000000000000'
        self.root.mkdir(parents=True)
        self.chrome = Chrome()
        self.chrome.add('about:blank')

    def browser(self):
        browser = Browser(self.root, rpc=self.chrome.rpc)
        host = Mock(owner=dict(OWNER))
        host.process_gone.return_value = False
        host.visibility.return_value = False
        host.page_targets.side_effect = self.chrome.targets
        browser.chrome = host
        browser.page_session_factory = lambda: self.chrome.cdp(browser)
        return browser

    def host(self, gone=False):
        """The app-side helper. Its Chrome identity checks have their own tests."""
        host = ChromeHost(self.root)
        host.persist(OWNER)
        host.process_gone = lambda owner: gone
        host.page_targets = self.chrome.targets
        host.close_target = self.chrome.close
        host.graceful_close = Mock()
        host.control_owned = Mock(return_value={'running': False})
        return host

    def call(self, browser, **arguments):
        return dispatch(browser, 'browser_assist', arguments)

    def parked(self, browser, url=FORM):
        session = browser.open(url)['session']
        self.assertTrue(self.call(browser, action='park', session=session, reason='Solve the CAPTCHA')['parked'])
        return session

    def app(self, session, **state):
        """The app echoes the parkId of the entry it saw."""
        state.setdefault('parkId', self.entry(session).get('parkId'))
        server.save(assist.folder(self.root) / (session + '.app.json'), state)

    def entry(self, session):
        return assist.load(self.root, session)

    def test_park_frees_the_agent_and_done_returns_the_same_tab(self):
        browser = self.browser()
        first = self.parked(browser)
        with self.assertRaises(Rejected):
            browser.read(first)  # A parked tab is not owned.
        second = browser.open(FORM)['session']  # Same address: page IDs must still not be mixed up.
        with self.assertRaisesRegex(Rejected, 'not pressed Done'):
            browser.close_session(second)
            self.call(browser, action='resume', session=first)
        self.app(first, doneAt=time.time())
        third = browser.open(FORM)['session']
        with self.assertRaisesRegex(Rejected, 'close_owned_session_first'):
            self.call(browser, action='resume', session=first)
        browser.close_session(third)
        other = self.chrome.add(FORM)
        resumed = self.call(browser, action='resume', session=first)
        self.assertEqual((resumed['session'], resumed['url']), (first, FORM))
        self.assertNotEqual(resumed['pageId'], other)
        self.assertEqual(self.chrome.pages[resumed['pageId']][0], self.entry(first)['targetId'])
        self.assertIsNone(self.chrome.pages[resumed['pageId']][2])  # The mark is gone from the page.
        self.assertEqual(self.entry(first)['state'], 'resumed')
        self.assertTrue(browser.close_session(first)['closed'])

    def test_done_of_an_earlier_parking_does_not_count_for_the_same_tab(self):
        browser = self.browser()
        with patch.object(assist.time, 'time', return_value=1_800_000_000.0):  # Both parkings in the same millisecond.
            session = self.parked(browser)
            first = self.entry(session)['parkId']
            self.app(session, doneAt=1_800_000_000.0, deadlineAt=1_800_000_100.0)
            self.call(browser, action='resume', session=session)
            self.assertTrue(self.call(browser, action='park', session=session, reason='Another CAPTCHA')['parked'])
        second = self.entry(session)['parkId']
        self.assertRegex(first, '^[0-9a-f]{16}$')
        self.assertRegex(second, '^[0-9a-f]{16}$')
        self.assertNotEqual(first, second)
        tab = assist.view(self.root, self.entry(session))
        self.assertEqual(tab['state'], 'waiting')
        self.assertNotIn('secondsLeft', tab)
        with self.assertRaisesRegex(Rejected, 'not pressed Done'):
            self.call(browser, action='resume', session=session)
        self.app(session, doneAt=time.time(), parkId=None)  # The app of an older version.
        self.assertFalse(assist.is_done(self.root, self.entry(session)))
        self.app(session, doneAt=time.time())
        self.assertTrue(self.call(browser, action='resume', session=session)['resumed'])

    def test_resume_tells_apart_addresses_that_only_begin_alike(self):
        browser = self.browser()
        session = self.parked(browser)
        self.app(session, doneAt=time.time())
        longer = self.chrome.add(FORM + ' (copy)')
        self.chrome.pages[longer][2] = session  # Only the address can tell this page apart.
        self.assertNotEqual(self.call(browser, action='resume', session=session)['pageId'], longer)

    def test_resume_finds_the_selected_tab(self):
        self.chrome = Chrome()
        browser = self.browser()
        session = self.parked(browser)
        self.assertIn(1, self.chrome.pages)  # The fake marks page 1 as [selected].
        self.app(session, doneAt=time.time())
        self.assertEqual(self.call(browser, action='resume', session=session)['pageId'], 1)

    def test_failed_resume_removes_its_mark_from_the_page(self):
        browser = self.browser()
        session = self.parked(browser)
        self.app(session, doneAt=time.time())
        self.chrome.on_list = Mock(side_effect=Rejected('list failed'))
        with self.assertRaisesRegex(Rejected, 'list failed'):
            self.call(browser, action='resume', session=session)
        self.assertEqual([page[2] for page in self.chrome.pages.values()], [None] * len(self.chrome.pages))
        self.assertEqual(self.entry(session)['state'], 'waiting')

    def test_a_new_connection_of_the_chat_can_resume(self):
        session = self.parked(self.browser())
        self.app(session, doneAt=time.time())
        restarted = self.browser()
        self.assertTrue(self.call(restarted, action='resume', session=session)['resumed'])
        self.assertEqual(restarted.session, session)

    def test_parked_tab_survives_open_and_browser_close_of_other_sessions(self):
        browser = self.browser()
        session = self.parked(browser)
        with self.assertRaisesRegex(Rejected, 'waits for the user'):
            dispatch(browser, 'browser_close', {'session': session})
        browser.close_session(browser.open('https://other.test/')['session'])
        self.assertEqual(browser.quit_idle_chrome(check_only=True), 'kept')
        self.assertEqual([t['openedBy'] for t in browser.kept_reason()['keptTabs']], ['parked'])
        self.assertIn(self.entry(session)['targetId'], self.chrome.targets())

    def test_park_after_browser_cards_still_knows_the_tab(self):
        browser = self.browser()
        session = browser.open(FORM)['session']
        observed = {'url': FORM, 'cards': [], 'readyState': 'complete', 'loading': False, 'truncated': False, 'empty': True,
                    'scroll': 0, 'placeholders': 0, 'bottom': True, 'next': None, 'visibility': 'visible'}
        with patch.object(browser, 'read_cards', return_value=observed):
            browser.cards(session, {'card': '.c', 'empty': '.e'}, timeout=2)
        self.assertTrue(self.call(browser, action='park', session=session, reason='Sign in')['parked'])

    def test_park_needs_a_reason_a_known_tab_and_a_free_place(self):
        browser = self.browser()
        session = browser.open(FORM)['session']
        for reason in (None, ' ', 'x' * (assist.MAX_REASON + 1)):
            with self.assertRaises(Rejected):
                self.call(browser, action='park', session=session, reason=reason)
        browser.checkpoint['targetId'] = 'F' * 32
        with self.assertRaisesRegex(Rejected, 'still owns it'):
            self.call(browser, action='park', session=session, reason='CAPTCHA')
        self.assertEqual(browser.session, session)
        browser.close_session(session)
        for _ in range(assist.MAX_PARKED):
            self.parked(browser)
        last = browser.open(FORM)['session']
        with self.assertRaisesRegex(Rejected, 'Five tabs'):
            self.call(browser, action='park', session=last, reason='CAPTCHA')

    def test_timeout_closes_only_the_parked_tab_and_then_frees_the_slot(self):
        browser = self.browser()
        session = self.parked(browser)
        target = self.entry(session)['targetId']
        working = browser.open('https://other.test/')['session']
        host = self.host()
        self.assertEqual(assist.close_parked(host, session, expired=False), {'state': 'waiting'})
        self.assertEqual(self.chrome.closed, [])
        result = assist.close_parked(host, session, expired=True)
        self.assertEqual((result['state'], result.get('kept')), ('expired', True))
        self.assertEqual(self.chrome.closed, [target])
        host.control_owned.assert_not_called()
        self.assertEqual(browser.evaluate('() => ({url: location.href})')['url'], 'https://other.test/')
        # Nothing is sent twice, and a tab that closed cannot come back.
        self.assertEqual(assist.close_parked(host, session, expired=True), {'state': 'expired'})
        self.assertEqual(self.chrome.closed, [target])
        self.app(session, doneAt=time.time())
        browser.close_session(working)
        with self.assertRaisesRegex(Rejected, 'no longer parked: expired'):
            self.call(browser, action='resume', session=session)
        self.assertTrue(dispatch(browser, 'browser_close', {'session': session})['alreadyClosed'])

    def test_last_parked_tab_quits_chrome_unless_an_outcome_is_unknown(self):
        for fence in (False, True):
            with self.subTest(fence=fence):
                session = self.parked(self.browser())
                host = self.host()
                marker = self.root / 'executor-in-flight.json'
                if fence:
                    marker.write_text('{}')
                result = assist.close_parked(host, session, expired=True)
                self.assertEqual((result['state'], result['running']), ('expired', fence))
                self.assertEqual(host.control_owned.call_count, 0 if fence else 1)
                marker.unlink(missing_ok=True)

    def test_unconfirmed_close_is_reported_and_never_repeated(self):
        session = self.parked(self.browser())
        host = self.host()
        host.close_target = Mock(return_value=False)
        self.assertEqual(assist.close_parked(host, session, expired=True), {'state': 'close_uncertain'})
        self.assertEqual(assist.close_parked(host, session, expired=True), {'state': 'close_uncertain'})
        host.close_target.assert_called_once()

    def attach(self, browser):
        """Give the client the real host helper, as after a reconnect."""
        browser.chrome = self.host()
        browser.chrome.owner = dict(OWNER)
        return browser.chrome

    def test_agent_closes_only_the_parked_tab_it_names(self):
        browser = self.browser()
        first, second = self.parked(browser), self.parked(browser)
        working = browser.open('https://other.test/')['session']
        live, target = browser.checkpoint['targetId'], self.entry(first)['targetId']
        self.attach(browser)
        states = []
        browser.chrome.close_target = lambda owner, t: states.append(self.entry(first)['state']) or self.chrome.close(owner, t)
        with patch.object(Browser, 'opened_tabs', return_value=[live, self.entry(second)['targetId']]):
            result = self.call(browser, action='close', session=first)
        self.assertEqual(result, {'closed': True, 'session': first, 'state': 'closed_by_agent'})
        self.assertEqual((self.chrome.closed, states), ([target], ['close_uncertain']))  # Recorded before the request.
        self.assertEqual((browser.session, self.entry(second)['state']), (working, 'waiting'))
        again = self.call(browser, action='close', session=first)
        self.assertEqual((again['alreadyEnded'], again['state']), (True, 'closed_by_agent'))
        self.assertEqual(self.chrome.closed, [target])
        with self.assertRaisesRegex(Rejected, 'no such parked tab'):
            self.call(browser, action='close', session='f' * 32)
        browser.close_session(working)
        self.call(browser, action='close', session=second)
        self.assertEqual(browser.quit_idle_chrome(check_only=True), 'idle')
        assist.purge(self.root, now=time.time() + 2 * assist.KEEP_ENDED_SECONDS)
        self.assertIsNone(self.entry(first))

    def test_unconfirmed_agent_close_is_never_repeated(self):
        browser = self.browser()
        session = self.parked(browser)
        self.attach(browser).close_target = Mock(return_value=False)
        with self.assertRaisesRegex(Rejected, 'did not confirm'):
            browser.close_parked(session, confirmation_timeout=0)
        with self.assertRaisesRegex(Rejected, 'did not confirm'):
            self.call(browser, action='close', session=session)
        browser.chrome.close_target.assert_called_once()
        self.assertEqual(self.entry(session)['state'], 'close_uncertain')

    def test_agent_close_of_a_gone_tab_or_chrome_sends_nothing(self):
        browser = self.browser()
        gone, exited = self.parked(browser), self.parked(browser)
        self.chrome.close(None, self.entry(gone)['targetId'])
        host = self.attach(browser)
        host.close_target = Mock(side_effect=AssertionError('no request'))
        self.assertEqual(self.call(browser, action='close', session=gone)['state'], 'tab_closed')
        host.process_gone = lambda owner: True
        with patch.object(ChromeHost, 'process_gone', return_value=True), \
             patch.object(ChromeHost, 'ensure', side_effect=AssertionError('launch')):
            for ended in (False, True):
                result = self.call(browser, action='close', session=exited)
                self.assertEqual((result['state'], result['browserQuit'], 'alreadyEnded' in result), ('browser_exited', 'none', ended))

    def test_close_browser_retires_parked_tabs_after_the_confirmed_exit(self):
        browser = self.browser()
        parked = self.parked(browser)
        working = browser.open('https://other.test/')['session']
        self.chrome.add('https://person.test/')
        host = self.attach(browser)
        host.endpoint = Mock(return_value='http://127.0.0.1:9222')
        host.graceful_close = Mock(side_effect=lambda owner: setattr(host, 'process_gone', lambda owner: True))
        self.assertEqual(dispatch(browser, 'browser_close', {'closeBrowser': True}),
                         {'closed': True, 'browserQuit': 'quit', 'parkedTabsClosed': 1})
        host.graceful_close.assert_called_once()
        self.assertEqual((self.entry(parked)['state'], browser.session, browser.chrome), ('closed_by_agent', None, None))
        self.assertEqual(browser.session_record(working)[1]['closedBy'], 'close_browser')

    def test_a_tab_or_chrome_closed_by_the_user_is_noticed(self):
        session = self.parked(self.browser())
        self.chrome.close(None, self.entry(session)['targetId'])
        self.assertEqual(assist.close_parked(self.host(), session, expired=False)['state'], 'tab_closed')
        session = self.parked(self.browser())
        self.assertEqual(assist.close_parked(self.host(gone=True), session, expired=False), {'state': 'browser_exited'})

    def test_idle_chat_loses_its_task_tabs_but_not_parked_or_personal_ones(self):
        browser = self.browser()
        parked = self.parked(browser)
        left_open = browser.open('https://left-open.test/')
        person = self.chrome.add('https://person.test/')
        host = self.host()
        self.assertTrue(assist.close_task_tabs(host)['kept'])
        self.assertEqual(self.chrome.closed, [browser.checkpoint['targetId']])
        self.assertEqual(sorted(p[1] for p in self.chrome.pages.values() if p[1] != 'about:blank'), [FORM, 'https://person.test/'])
        self.assertEqual(self.entry(parked)['state'], 'waiting')
        self.assertIn(person, self.chrome.pages)
        record = json.loads((self.root / 'records' / (left_open['session'] + '.json')).read_text())
        self.assertEqual(record['state'], 'orphan_closed')

    def test_stale_record_of_a_parked_tab_does_not_close_it(self):
        browser = self.browser()
        parked = self.parked(browser)
        target = self.entry(parked)['targetId']
        # An executor that died left another open record of the same tab.
        server.save(self.root / 'records' / ('e' * 32 + '.json'), {'session': 'e' * 32, 'state': 'opened', 'targetId': target})
        left_open = browser.open('https://left-open.test/')
        left_target = browser.checkpoint['targetId']
        with patch.object(Browser, 'opened_tabs', return_value=[target]):
            self.assertTrue(assist.close_task_tabs(self.host())['kept'])
        self.assertEqual(self.chrome.closed, [left_target])
        self.assertEqual(self.entry(parked)['state'], 'waiting')
        self.assertTrue(left_open['session'])

    def test_close_waits_for_the_tabs_a_site_opened(self):
        first, popup = 'A' * 32, 'B' * 32
        host = self.host()
        host.close_target = Mock(return_value=True)
        host.page_targets = Mock(side_effect=[{popup: 'https://popup.test/'}, {}])
        with patch.object(Browser, 'opened_tabs', return_value=[popup]), patch.object(assist.time, 'sleep'):
            self.assertEqual(assist.close_targets(host, [first]), {first})
        self.assertEqual(host.page_targets.call_count, 2)
        self.assertEqual(host.close_target.call_count, 2)
        # A popup that stays is not reported as a closed task tab, and does not hide that the task tab closed.
        host.page_targets = Mock(return_value={popup: 'https://popup.test/'})
        with patch.object(Browser, 'opened_tabs', return_value=[popup]):
            self.assertEqual(assist.close_targets(host, [first], seconds=0), {first})

    def test_forgotten_tab_is_closed_with_chrome_and_the_connected_agent_can_open_again(self):
        browser = self.browser()
        forgotten = browser.open(FORM)['session']
        host = self.host()
        self.assertEqual(assist.close_task_tabs(host), {'running': False})
        host.control_owned.assert_called_once_with(True)
        # The chat continues on the same connection: it owns no tab, and no call is taken for an unknown outcome.
        with self.assertRaisesRegex(Rejected, 'Open the page again with browser_open'):
            dispatch(browser, 'browser_read', {'session': forgotten})
        self.assertFalse(browser.failed)
        self.assertTrue(dispatch(browser, 'browser_close', {'session': forgotten})['alreadyClosed'])
        self.assertTrue(dispatch(browser, 'browser_open', {'url': FORM})['session'])

    def test_blank_chrome_of_a_killed_executor_quits(self):
        browser = self.browser()
        browser.close_session(browser.open(FORM)['session'])  # The executor dies here, before its scheduled quit.
        host = self.host()
        self.assertEqual(assist.close_task_tabs(host), {'running': False})
        host.control_owned.assert_called_once_with(True)
        self.assertEqual(self.chrome.closed, [])

    def test_idle_chat_keeps_tabs_with_an_unknown_outcome(self):
        browser = self.browser()
        browser.open(FORM)
        browser.checkpoint['outcomeUnknown'] = True
        browser.persist()
        self.assertTrue(assist.close_task_tabs(self.host())['kept'])
        self.assertEqual(self.chrome.closed, [])

    def test_wait_ends_on_done_or_close_without_using_the_executor(self):
        session = self.parked(self.browser())
        remote = broker.RemoteBrowser(self.root, self.root, 'en')
        remote.connect = Mock(side_effect=AssertionError('the executor must stay free'))
        self.app(session, deadlineAt=time.time() + 100)
        tabs = remote.call('browser_assist', {'action': 'wait', 'seconds': 1})['tabs']
        self.assertEqual((tabs[0]['state'], tabs[0]['secondsLeft'] > 90), ('waiting', True))
        timer = threading.Timer(0.2, self.app, args=[session], kwargs={'doneAt': time.time()})
        timer.start()
        started = time.monotonic()
        tabs = remote.call('browser_assist', {'action': 'wait', 'seconds': 30})['tabs']
        self.assertEqual(tabs[0]['state'], 'done')
        self.assertLess(time.monotonic() - started, 5)
        assist.close_parked(self.host(), session, expired=True)
        result = remote.call('browser_assist', {'action': 'wait', 'session': session, 'seconds': 30})
        self.assertEqual(result['tabs'][0]['state'], 'expired')
        for arguments in ({'action': 'wait', 'seconds': assist.MAX_WAIT + 1}, {'action': 'status', 'session': 'f' * 32},
                          {'action': 'status', 'session': '../' + session}):
            with self.assertRaises(Rejected):
                remote.call('browser_assist', arguments)

    def test_guidance_ends_unattended_runs_instead_of_looping_wait(self):
        self.addCleanup(setattr, server, 'LANGUAGE', server.LANGUAGE)
        for language, no_loop, old in (('en', r'(without looping|not loop) (action=)?wait', 'repeat|must wait|Wait with'),
                                       ('ru', r'(без цикла|в цикле) (action=)?wait', 'повторя|должен дождаться|Жди через')):
            server.LANGUAGE = language
            browser = self.browser()
            session = browser.open(FORM)['session']
            parked = self.call(browser, action='park', session=session, reason='Solve the CAPTCHA')['next']
            waiting = assist.observe(self.root, {'action': 'status', 'session': session}, threading.Event())['next']
            with self.assertRaises(Rejected) as raised:
                self.call(browser, action='resume', session=session)
            described = next(t['description'] for t in server.catalog() if t['name'] == 'browser_assist')
            for text in (parked, waiting, str(raised.exception), described):
                self.assertRegex(text, no_loop)
                self.assertNotRegex(text, old)

    def test_another_chat_cannot_see_or_resume_the_tab(self):
        session = self.parked(self.browser())
        self.app(session, doneAt=time.time())
        self.root = self.root.with_name('b0000000-0000-4000-8000-000000000000')
        self.root.mkdir()
        self.assertEqual(assist.entries(self.root), [])
        with self.assertRaisesRegex(Rejected, 'no such parked tab'):
            self.call(self.browser(), action='resume', session=session)

    def test_ended_entries_are_dropped_after_a_day(self):
        session = self.parked(self.browser())
        assist.purge(self.root, now=time.time() + 2 * assist.KEEP_ENDED_SECONDS)
        self.assertIsNotNone(self.entry(session))
        assist.close_parked(self.host(gone=True), session, expired=False)
        assist.purge(self.root)
        self.assertIsNotNone(self.entry(session))
        assist.purge(self.root, now=time.time() + 2 * assist.KEEP_ENDED_SECONDS)
        self.assertIsNone(self.entry(session))


if __name__ == '__main__':
    unittest.main()
