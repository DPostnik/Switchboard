#!/usr/bin/env python3
"""Tests of scripts/check-app-identity.py: the repository passes; a leaked old name and a changed copy fail."""
import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('check_app_identity', ROOT / 'scripts/check-app-identity.py')
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

# Joined at run time, so that this file holds no old name.
MODULE, MODEL, OPTIMIZER = 'Context' + 'Desk', 'Desk' + 'Model', 'Head' + 'room'


def read(path):
    return (ROOT / path).read_text(encoding='utf-8')


def leaks(text, path='Sources/New.swift', allowed=None):
    return check.name_errors([(path, text.encode())], {}, {path: allowed} if allowed else {})


class IdentityTests(unittest.TestCase):
    def test_repository_passes(self):
        self.assertEqual(check.sync_errors(read), [])
        self.assertEqual(check.name_errors(check.repository_files()), [])

    def test_old_names_fail_in_text_and_paths(self):
        for name in (MODULE, MODEL, OPTIMIZER, 'context' + '-desk-cpu', 'Context' + ' Desk', 'context' + '_desk', 'CONTEXT' + ' DESK',
                     'Context' + 'CoreTests', 'Context' + 'Transcript', 'Context' + 'Probe', 'codex-head' + 'room', 'Codex ' + OPTIMIZER,
                     'desk' + 'PopoverSurface', 'acp' + MODEL, 'SWITCHBOARD_' + 'DESK_STREAM_MODE'):
            with self.subTest(name=name):
                self.assertEqual(len(leaks(f'let a = 1\nuse {name} here')), 1)
        self.assertEqual(leaks(f'a\n{MODULE}'), [f"Sources/New.swift:2: old name '{MODULE}'"])
        self.assertEqual(len(leaks('', path=f'Sources/{MODULE}/A.swift')), 1)

    def test_ordinary_words_pass(self):
        self.assertEqual(leaks('desktop Desktop desk DESKTOP ContextCompaction context core'), [])

    def test_allowed_file_still_fails_on_another_old_name(self):
        item = MODULE + '.MobileRemote.v1'
        self.assertEqual(leaks(f'"{item}"', allowed={item}), [])
        for extra in (MODULE, MODEL, item + '2'):
            with self.subTest(extra=extra):
                self.assertEqual(len(leaks(f'"{item}" {extra}', allowed={item})), 1)

    def test_real_allowlist_rejects_an_extra_leak(self):
        for path in check.ALLOWED_TOKENS:
            with self.subTest(path=path):
                data = (path, (read(path) + f'\n{MODEL} {MODULE}\n').encode())
                errors = check.name_errors([data], {}, {path: check.ALLOWED_TOKENS[path]})
                self.assertEqual(len(errors), 2, errors)

    def test_unused_allowlist_entries_fail(self):
        self.assertIn('is not used', leaks('clean', allowed={MODULE})[0])
        self.assertIn('does not exist', check.name_errors([], {'gone.md': 'history'}, {})[0])

    def test_changed_identity_fails_for_every_value_and_copy(self):
        identity = json.loads(read('app-identity.json'))
        for section, values in identity.items():
            for key in values:
                with self.subTest(key=key):
                    changed = json.loads(json.dumps(identity))
                    changed[section][key] += 'X'
                    self.assertTrue(check.sync_errors(lambda path: json.dumps(changed) if path == 'app-identity.json' else read(path)))
        name, stable = identity['display']['name'], identity['stableIds']
        for path, old in (('Sources/AppCore/AppIdentity.swift', name), ('Package.swift', stable['swiftProductName']), ('Web/index.html', name),
                          ('Web/public/manifest.webmanifest', name), ('Web/public/offline.html', name), ('Web/public/sw.js', name),
                          ('UserChromeExtension/manifest.json', '__MSG_appName__'), ('UserChromeExtension/_locales/en/messages.json', name),
                          ('UserChromeExtension/_locales/ru/messages.json', name),
                          ('UserChromeExtension/controller.js', stable['nativeMessagingHost']),
                          ('ChatDirectoryRuntime/host_tools.py', stable['legacyRestartNotification']),
                          ('BrowserRuntime/broker.py', stable['browserIpcPrefix'])):
            with self.subTest(path=path):
                errors = check.sync_errors(lambda p: read(p).replace(old, 'Other') if p == path else read(p))
                self.assertTrue(errors and all(error.startswith(path) for error in errors), errors)


if __name__ == '__main__':
    unittest.main()
