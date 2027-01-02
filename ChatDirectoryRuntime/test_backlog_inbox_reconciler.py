"""Tests of `backlog_inbox_reconciler.py` over real files. Run: `python3 -m unittest ChatDirectoryRuntime/test_backlog_inbox_reconciler.py`."""
import sys

sys.dont_write_bytecode = True

import hashlib
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parent / "backlog_inbox_reconciler.py"
_spec = importlib.util.spec_from_file_location("backlog_inbox_reconciler_under_test", SCRIPT)
reconciler = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(reconciler)
backlog = reconciler.backlog

BACKLOG = """---
title: Backlog
---

## Projects

### shop ([[projects/shop]])
- [ ] **Raw one** [raw] [light] — some text. _(added 2026-12-01)_
- [ ] **Decide** [needs_decision] — some text. _(added 2026-12-01)_
- [ ] **Later** [deferred] — some text. _(added 2026-12-01)_
- [ ] **Untagged** — some text. _(added 2026-12-01)_
- [ ] **Outside** [waiting_external] — some text. _(added 2026-12-01)_
- [ ] **Go** [ready] — some text. _(added 2026-12-01)_
- [ ] **Twin** [raw] — a
- [ ] **Twin** [raw] — b

### other
- [ ] **Foreign** [raw] — some text. _(added 2026-12-01)_

## Ideas
- [ ] **Idea** [raw] — some text
"""


def frontmatter(sender="shop", status="open", mode="send"):
    return f"---\nfrom: {sender}\nto: hub\nkind: task\ncreated: 2026-12-31\nstatus: {status}\n" + (f"mode: {mode}\n" if mode else "") + "---\n\n"


def add(bullet, title="New", section="shop", **meta):
    return (frontmatter(**meta) + f"# Добавить в `wiki/backlog.md` задачу: {title}\n\n"
            f"- **Что изменить:** добавить пункт в секцию `### {section}` файла `wiki/backlog.md`:\n  - `{bullet}`\n- **Откуда:** Switchboard.\n")


def update(title, status=None, details=None, content_hash=None, section="shop", extra="", **meta):
    return (frontmatter(**meta) + f"# Обновить задачу в `wiki/backlog.md`: {title}\n\n"
            f"- **Что изменить:** обновить пункт «{title}» в секции `### {section}` файла `wiki/backlog.md`, сохранив теги трудоёмкости и дату.\n"
            + (f"- **Новый статус:** `[{status}]`\n" if status else "") + (f"- **Добавить в описание:** {details}\n" if details else "")
            + (f"- **Проверка (`content_hash` на момент записи):** `{content_hash}`\n" if content_hash else "") + extra + "- **Откуда:** Switchboard.\n")


def close(title, resolution=None, content_hash=None, section="shop", **meta):
    return (frontmatter(**meta) + f"# Закрыть задачу в `wiki/backlog.md`: {title}\n\n"
            f"- **Что изменить:** закрыть/удалить пункт «{title}» в секции `### {section}` файла `wiki/backlog.md` (и закрыть связанную открытую записку в `inbox/`, если пункт ещё не был перенесён).\n"
            + (f"- **Итог / проверка:** {resolution}\n" if resolution else "")
            + (f"- **Проверка (`content_hash` на момент записи):** `{content_hash}`\n" if content_hash else "") + "- **Откуда:** Switchboard.\n")


class ReconcilerTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.hub = Path(os.path.realpath(folder.name)) / "hub"
        self.inbox, self.done, self.file = self.hub / "inbox/hub", self.hub / "inbox/done", self.hub / "wiki/backlog.md"
        self.inbox.mkdir(parents=True)
        self.file.parent.mkdir()
        self.file.write_bytes(BACKLOG.encode())

    def note(self, text, name="note.md"):
        (self.inbox / name).write_bytes(text.encode())

    def run_it(self, hub_name=None, approvals=()):
        return reconciler.reconcile(self.hub, "wiki/backlog.md", "inbox", hub_name, approvals)

    def approval(self, title, details=None, section="shop"):
        item = next(item for item in backlog._parse_backlog_markdown(self.file.read_text())[0] if item["title"] == title)
        before = backlog.compute_content_hash(title, item["details"])
        after = backlog.compute_content_hash(title, f"{item['details']} {details}") if details else None
        return {"section": section, "title": title, "content_hash": before, "applied_hash": after}

    def line(self, title):
        return next(line for line in self.file.read_text().splitlines() if f"**{title}**" in line)

    def assert_refused(self, text, reason):
        before = self.file.read_bytes()
        self.note(text)
        report = self.run_it()
        key = "promotion_requested" if reason == "promotion_refused" else "unprocessable"
        self.assertEqual([(entry["file"], entry["reason"]) for entry in report[key]], [("note.md", reason)], report)
        self.assertEqual(len(report["unprocessable"]) + len(report["promotion_requested"]), 1)
        self.assertEqual((report["applied"], report["changed"]), ([], False))
        self.assertEqual(self.file.read_bytes(), before)
        self.assertEqual((self.inbox / "note.md").read_bytes(), text.encode())

    def assert_only_changed(self, title):
        before, after = BACKLOG.splitlines(), self.file.read_text().splitlines()
        self.assertEqual([old for old, new in zip(before, after) if old != new], [line for line in before if f"**{title}**" in line])
        self.assertEqual(len(before), len(after))

    def test_add_goes_to_the_end_of_its_section(self):
        bullet = "- [ ] **New** [raw] [light] — uses `code` here _(added 2026-12-31)_"
        self.note(add(bullet))
        report = self.run_it()
        self.assertEqual([entry["action"] for entry in report["applied"]], ["add"])
        self.assertTrue(report["changed"])
        self.assertEqual(self.file.read_text(), BACKLOG.replace("### other\n", f"{bullet}\n### other\n"))
        self.assertEqual([path.name for path in self.done.iterdir()], ["note.md"])
        self.assertEqual(list(self.inbox.iterdir()), [])
        self.assertEqual(report["backlog_sha256"], hashlib.sha256(self.file.read_bytes()).hexdigest())
        self.assertEqual(report["backlog_mtime_ns"], self.file.stat().st_mtime_ns)
        self.assertEqual(report["provenance"], "fileTag")

    def test_add_keeps_line_endings_and_a_missing_last_one(self):
        self.file.write_bytes(b"### other\r\n- [ ] **A** [raw]\r\n\r\n### shop\r\n- [ ] **B** [raw]")
        self.note(add("- [ ] **New** [raw]"))
        self.run_it()
        self.assertEqual(self.file.read_bytes(), b"### other\r\n- [ ] **A** [raw]\r\n\r\n### shop\r\n- [ ] **B** [raw]\r\n- [ ] **New** [raw]\r\n")

    def test_add_that_is_already_there_is_only_moved(self):
        self.note(add("- [ ] **Later** [deferred] — some text. _(added 2026-12-01)_", title="Later"))
        report = self.run_it()
        self.assertEqual((len(report["applied"]), report["changed"]), (1, False))
        self.assertEqual(self.file.read_text(), BACKLOG)
        self.assert_refused(add("- [ ] **Later** [raw] — another", title="Later"), "ambiguous")

    def test_update_matches_the_hash_that_switchboard_expects(self):
        item = next(item for item in backlog._parse_backlog_markdown(BACKLOG)[0] if item["title"] == "Raw one")
        self.note(update("Raw one", "needs_decision", "More text", backlog.compute_content_hash(item["title"], item["details"])))
        self.assertEqual(len(self.run_it()["applied"]), 1)
        self.assertEqual(self.line("Raw one"), "- [ ] **Raw one** [needs_decision] [light] — some text. More text _(added 2026-12-01)_")
        self.assert_only_changed("Raw one")

    def test_a_ready_item_can_be_demoted_and_closed_but_not_extended(self):
        self.assert_refused(update("Go", details="Also do this"), "promotion_refused")
        self.note(update("Go", "deferred"))
        self.assertEqual(len(self.run_it()["applied"]), 1)
        self.assertIn("**Go** [deferred]", self.line("Go"))
        self.file.write_text(BACKLOG)
        self.note(close("Go", "Done in abc [[ready]]"))
        self.assertEqual(len(self.run_it()["applied"]), 1)
        self.assertRegex(self.line("Go"), r"^- \[x\] \*\*Go\*\* \[ready\] .* — done \d{4}-\d\d-\d\d: Done in abc ready$")
        self.assert_only_changed("Go")

    def test_nothing_becomes_ready(self):
        for title in ("Raw one", "Decide", "Later", "Untagged", "Go"):
            with self.subTest(title):
                self.assert_refused(update(title, "ready"), "promotion_refused")
        for bullet in ("- [ ] **New** [ready] — x", "- [ ] **New** [raw] — x [READY]", "- [ ] **New [ready]** [raw] — x"):
            with self.subTest(bullet):
                self.assert_refused(add(bullet), "promotion_refused")

    def test_a_decision_of_the_user_makes_exactly_its_item_ready(self):
        approvals = [self.approval("Decide", "Use A"), self.approval("Raw one"), self.approval("Go", "Also B")]
        self.note(update("Decide", "ready", "Use A"), "a.md")
        self.note(update("Raw one", "ready"), "b.md")
        self.note(update("Go", details="Also B"), "c.md")
        self.note(update("Later", "ready"), "d.md")
        report = self.run_it(approvals=approvals)
        self.assertEqual([entry["file"] for entry in report["applied"]], ["a.md", "b.md", "c.md"], report)
        self.assertEqual([entry["file"] for entry in report["promotion_requested"]], ["d.md"])
        self.assertEqual(self.line("Decide"), "- [ ] **Decide** [ready] — some text. Use A _(added 2026-12-01)_")
        self.assertIn("**Raw one** [ready] [light]", self.line("Raw one"))
        self.assertIn("**Go** [ready] — some text. Also B", self.line("Go"))

    def test_a_decision_covers_no_other_change(self):
        approval = self.approval("Decide", "Use A")
        for text, approvals in ((update("Decide", "ready", "Use B"), [approval]), (update("Decide", "ready"), [approval]),
                                (update("Decide", "ready", "Use A"), [self.approval("Decide")]),
                                (update("Decide", "ready", "Use A"), [{**approval, "section": "other"}]),
                                (update("Decide", "ready", "Use A"), [{**approval, "title": "Later"}]),
                                (update("Decide", "ready", "Use A"), [{**approval, "content_hash": "0" * 64}]),
                                (add("- [ ] **New** [ready] — x"), [{**approval, "title": "New"}])):
            with self.subTest(text=text, approvals=approvals):
                self.note(text)
                report = self.run_it(approvals=approvals)
                self.assertEqual([entry["reason"] for entry in report["promotion_requested"]], ["promotion_refused"], report)
                self.assertEqual(self.file.read_text(), BACKLOG)
        self.note(update("Outside", "ready"))
        self.assertEqual(self.run_it(approvals=[self.approval("Outside")])["unprocessable"][0]["reason"], "waiting_external_refused")

    def test_tags_and_dates_in_details_lose_their_meaning(self):
        for details in ("[ready] x", "[[ready]] x", "[[[ReadY]]] [heavy] x", "_(added 2020-01-01)_ [ready]"):
            with self.subTest(details):
                self.file.write_text(BACKLOG)
                self.note(update("Untagged", details=details))
                self.assertEqual(len(self.run_it()["applied"]), 1)
                item = next(item for item in backlog._parse_backlog_markdown(self.file.read_text())[0] if item["title"] == "Untagged")
                self.assertEqual((item["readiness"], item["effort"], item["added"]), (None, None, "2026-12-01"))

    def test_waiting_external_is_never_touched(self):
        for text in (update("Outside", "raw"), update("Outside", "ready"), update("Outside", details="x"), close("Outside", "x")):
            self.assert_refused(text, "waiting_external_refused")

    def test_sections_are_isolated(self):
        self.assert_refused(update("Foreign", "deferred", section="other"), "cross_section_refused")
        self.assert_refused(close("Foreign", section="other"), "cross_section_refused")
        self.assert_refused(add("- [ ] **New** [raw]", section="other"), "cross_section_refused")
        self.assert_refused(update("Foreign", "deferred"), "unmatched")
        self.assert_refused(add("- [ ] **New** [raw]", section="missing"), "unmatched")
        # `##` headings are no project sections.
        self.assert_refused(update("Idea", "deferred", section="Ideas", sender="Ideas"), "unmatched")
        self.note(update("Foreign", "deferred", section="other", sender="hub"))
        self.assertEqual(len(self.run_it()["applied"]), 1)
        self.assert_only_changed("Foreign")

    def test_refusals_of_the_match(self):
        self.assert_refused(update("Twin", "deferred"), "ambiguous")
        self.assert_refused(update("Raw", "deferred"), "unmatched")
        self.assert_refused(update("Raw one", "deferred", content_hash="0" * 64), "hash_conflict")
        self.assert_refused(close("Raw one", content_hash="0" * 64), "hash_conflict")
        self.assert_refused(update("Raw one", "deferred").replace("в `wiki/backlog.md`:", "в `wiki/tasks.md`:"), "unmatched")
        self.file.write_text(BACKLOG + "\n### shop\n- [ ] **Other shop** [raw]\n")
        self.assert_refused(update("Raw one", "deferred"), "ambiguous")

    def test_a_close_note_of_one_closed_item_is_only_archived(self):
        closed = BACKLOG.replace("- [ ] **Later**", "- [x] **Later**").replace("- [ ] **Twin**", "- [x] **Twin**").replace("- [ ] **Foreign**", "- [x] **Foreign**")
        self.file.write_text(closed)
        before = self.file.stat()
        self.note(close("Later", content_hash="0" * 64))
        report = self.run_it()
        self.assertEqual([(entry["file"], entry["already_closed"]) for entry in report["applied"]], [("note.md", True)])
        self.assertEqual((report["changed"], report["unprocessable"]), (False, []))
        self.assertEqual((self.file.stat().st_ino, self.file.stat().st_mtime_ns, self.file.read_text()), (before.st_ino, before.st_mtime_ns, closed))
        self.assertEqual([path.name for path in self.done.iterdir()], ["note.md"])
        self.assert_refused(update("Later", "deferred"), "target_already_closed")
        self.assert_refused(update("Twin", details="x"), "target_already_closed")
        self.assert_refused(close("Twin"), "ambiguous")
        # Closed in another section only.
        self.assert_refused(close("Foreign"), "unmatched")
        self.assert_refused(close("Later", mode="stop"), "unsupported_mode")
        # An open item with the same title is the target.
        self.file.write_text(closed.replace("- [x] **Twin** [raw] — b", "- [ ] **Twin** [raw] — b"))
        self.note(close("Twin"))
        report = self.run_it()
        self.assertTrue(report["changed"] and "already_closed" not in report["applied"][0])

    def test_a_refused_note_has_a_bounded_clean_preview(self):
        secret = "sk-" + "a1B2" * 8
        self.note(frontmatter(mode="stop") + f"# Stop\n\nUse\x00 {secret} \u202eand\n" + "long " * 100, "a.md")
        self.note(frontmatter() + "# A thought\n\nDo it.\n", "b.md")
        self.note(frontmatter() + "x" * (reconciler.PREVIEW_CHARS - 10) + " " + secret, "c.md")
        self.note(update("Twin", "deferred"), "d.md")
        previews = {entry["file"]: entry["preview"] for entry in self.run_it()["unprocessable"]}
        self.assertTrue(previews["a.md"].startswith("# Stop Use [redacted] and long"), previews["a.md"])
        self.assertEqual(previews["b.md"], "# A thought Do it.")
        self.assertNotIn("sk-", previews["c.md"])
        self.assertIn("Twin", previews["d.md"])
        for preview in previews.values():
            self.assertLessEqual(len(preview), reconciler.PREVIEW_CHARS)
            self.assertTrue(preview.isprintable(), preview)

    def archive(self, name):
        return subprocess.run(["/usr/bin/python3", "-I", "-B", str(SCRIPT), "--hub-dir", str(self.hub), "--archive-note=" + name], capture_output=True, text=True)

    def test_one_note_is_archived_by_name(self):
        self.note("a", "-one.md")
        self.note("b", "two.md")
        self.done.mkdir()
        (self.done / "-one.md").write_text("old")
        done = self.archive("-one.md")
        self.assertEqual(json.loads(done.stdout), {"archived": True, "file": "-one.md", "done_file": "-one-2.md"}, done.stderr)
        self.assertEqual(((self.done / "-one.md").read_text(), (self.done / "-one-2.md").read_text()), ("old", "a"))
        self.assertEqual([path.name for path in self.inbox.iterdir()], ["two.md"])
        self.assertEqual(self.file.read_text(), BACKLOG)
        self.assertEqual(self.archive("-one.md").returncode, 1)

    def test_archive_refuses_everything_but_a_note_of_the_inbox(self):
        outside = self.hub / "inbox/outside.md"
        outside.write_text("x")
        self.note("x", ".hidden.md")
        self.note("x", "x.txt")
        (self.inbox / "folder.md").mkdir()
        (self.inbox / "link.md").symlink_to(outside)
        before = sorted(path.name for path in self.inbox.iterdir())
        for name in ("", ".md", ".hidden.md", "x.txt", "folder.md", "link.md", "missing.md", "../outside.md", "..\\outside.md", "a..md", str(outside), "hub/x.md", "x\n.md"):
            with self.subTest(name):
                done = self.archive(name)
                self.assertEqual((done.returncode, done.stdout), (1, ""))
        self.assertEqual((sorted(path.name for path in self.inbox.iterdir()), outside.exists(), self.done.exists()), (before, True, False))

    def test_notes_without_the_known_form_are_refused(self):
        self.assert_refused(update("Raw one", "deferred", mode="stop"), "unsupported_mode")
        self.assert_refused(update("Raw one", "deferred", mode=None), "unsupported_mode")
        self.assert_refused("Please look at this.\n", "unsupported_mode")
        self.assert_refused(frontmatter() + "# A thought\n\nDo it.\n", "unstructured")
        self.assert_refused(frontmatter() + "# Update the docs\n\nDo it.\n", "unstructured")
        self.assert_refused(update("Raw one"), "unstructured")
        self.assert_refused(update("Raw one", "deferred").replace("`### shop`", "shop"), "unstructured")
        self.assert_refused(update("Raw one", "deferred", extra="- **Also:** do that\n"), "unstructured")

    def test_invalid_payloads_are_refused(self):
        self.assert_refused(update("Raw one", details="x <!-- hidden"), "invalid_payload")
        self.assert_refused(close("Raw one", "x --> y"), "invalid_payload")
        self.assert_refused(add("- [ ] **New** [raw] — <!-- x -->"), "invalid_payload")
        for hidden in ("\n- [ ] **Smuggled** [raw]", "\u2028- [ ] **Smuggled** [raw]", "\x0bx", "\rx", "\x85x", "\ty", "\x00"):
            with self.subTest(repr(hidden)):
                self.assert_refused(update("Raw one", details="x" + hidden), "invalid_payload")
                self.assert_refused(close("Raw one", "x" + hidden), "invalid_payload")
                self.assert_refused(add("- [ ] **New** [raw] — x" + hidden), "invalid_payload")
        self.assert_refused(update("Raw one", "done"), "invalid_payload")
        self.assert_refused(update("Raw one", "deferred", content_hash="abc"), "invalid_payload")
        self.assert_refused(update("Raw one", "raw", extra="- **Новый статус:** `[deferred]`\n"), "invalid_payload")
        self.assert_refused(update("Raw one", "deferred").replace("«Raw one»", "«Later»"), "invalid_payload")
        self.assert_refused(update("Raw one", details="x" * 5000), "invalid_payload")

    def test_closed_notes_and_other_files_are_skipped(self):
        self.note(update("Raw one", "deferred").replace("status: open", "status: done"))
        self.note("x", ".hidden.md")
        self.note("x", "x.txt")
        outside = self.hub / "outside.md"
        outside.write_text(update("Raw one", "deferred"))
        (self.inbox / "link.md").symlink_to(outside)
        report = self.run_it()
        self.assertEqual((report["applied"], report["unprocessable"], report["promotion_requested"]), ([], [], []))
        self.assertEqual(self.file.read_text(), BACKLOG)

    def test_good_notes_apply_next_to_a_refused_one(self):
        self.note(update("Raw one", "deferred"), "a.md")
        self.note(update("Decide", "ready"), "b.md")
        self.note(close("Later"), "c.md")
        report = self.run_it()
        self.assertEqual([entry["file"] for entry in report["applied"]], ["a.md", "c.md"])
        self.assertEqual([path.name for path in self.inbox.iterdir()], ["b.md"])
        # Nothing is left to apply, so a second run writes nothing.
        before = self.file.stat()
        self.assertFalse(self.run_it()["changed"])
        self.assertEqual((self.file.stat().st_ino, self.file.stat().st_mtime_ns), (before.st_ino, before.st_mtime_ns))

    def test_a_repeated_update_without_a_hash_adds_its_text_once(self):
        for _ in range(2):
            self.note(update("Raw one", details="More text"))
            self.assertEqual(len(self.run_it()["applied"]), 1)
        self.assertEqual(self.line("Raw one").count("More text"), 1)
        self.assertEqual(sorted(path.name for path in self.done.iterdir()), ["note-2.md", "note.md"])

    def test_a_linked_done_folder_stops_everything(self):
        target = self.hub / "elsewhere"
        target.mkdir()
        self.done.symlink_to(target)
        self.note(update("Raw one", "deferred"))
        with self.assertRaises(ValueError):
            self.run_it()
        self.assertEqual(self.file.read_text(), BACKLOG)
        self.assertEqual(list(target.iterdir()), [])

    def lint(self, body):
        script = self.hub / "scripts/wiki_lint.py"
        script.parent.mkdir(exist_ok=True)
        script.write_text(body)
        return script

    def test_a_failed_lint_rolls_everything_back(self):
        self.lint("import sys\nprint('broken page')\nsys.exit(1)\n")
        self.note(update("Raw one", "deferred"))
        report = self.run_it()
        self.assertEqual((report["lint_ran"], report["lint_ok"], report["lint_error"]), (True, False, "broken page"))
        self.assertEqual((report["applied"], report["changed"], report["unprocessable"][0]["reason"]), ([], False, "lint_failed"))
        self.assertEqual(self.file.read_bytes(), BACKLOG.encode())
        self.assertEqual([path.name for path in self.inbox.iterdir()], ["note.md"])
        self.assertFalse(self.done.exists())
        self.assertEqual(report["backlog_mtime_ns"], self.file.stat().st_mtime_ns)

    def test_the_lint_sees_the_change_and_a_linked_one_does_not_run(self):
        script = self.lint("import sys\nsys.exit(0 if '**Raw one** [deferred]' in open('wiki/backlog.md').read() else 1)\n")
        self.note(update("Raw one", "deferred"))
        report = self.run_it()
        self.assertEqual((report["lint_ran"], report["lint_ok"], len(report["applied"])), (True, True, 1))
        # Without a change there is nothing to check.
        self.assertFalse(self.run_it()["lint_ran"])
        script.rename(self.hub / "real.py")
        script.symlink_to(self.hub / "real.py")
        self.note(update("Later", "raw"))
        report = self.run_it()
        self.assertEqual((report["lint_ran"], len(report["applied"])), (False, 1))

    def test_a_failed_move_rolls_everything_back(self):
        self.note(update("Raw one", "deferred"), "a.md")
        self.note(update("Later", "raw"), "b.md")
        real = os.link

        def link(source, target):
            if Path(source).name == "b.md":
                raise PermissionError("no")
            real(source, target)
        with mock.patch.object(reconciler.os, "link", link), self.assertRaises(OSError):
            self.run_it()
        self.assertEqual(self.file.read_bytes(), BACKLOG.encode())
        self.assertEqual(sorted(path.name for path in self.inbox.iterdir()), ["a.md", "b.md"])

    def test_notes_of_the_real_writer_are_understood(self):
        project = self.hub.parent / "shop"
        project.mkdir()
        options = mock.Mock(backlog_project=str(project), backlog_project_name="shop", backlog_project_id="p", backlog_hub=str(self.hub),
                            backlog_hub_file="wiki/backlog.md", backlog_hub_inbox="inbox", backlog_allow_writes=True, chat="c")
        backlog.add_backlog_item(options, {"title": "Написать: `x`", "details": "a\nb", "status": "raw", "source": "hub"})
        answer = backlog.update_backlog_item(options, {"item": "Raw one", "status": "deferred", "details_append": "Ещё\nтекст", "source": "hub"})
        backlog.host_close_backlog_item(options, {"item": "Later", "resolution": "Done", "source": "hub"})
        backlog.close_backlog_item(options, {"item": "Decide", "resolution": "Done", "source": "hub"})
        report = self.run_it()
        self.assertEqual(len(report["applied"]), 4, report)
        item = next(item for item in backlog._parse_backlog_markdown(self.file.read_text())[0] if item["title"] == "Raw one")
        self.assertEqual(backlog.compute_content_hash(item["title"], item["details"]), answer["expected_applied_content_hash"])

    def test_the_command_line(self):
        self.note(update("Decide", "ready"))
        command = ["/usr/bin/python3", "-I", "-B", str(SCRIPT), "--hub-dir"]
        done = subprocess.run(command + [str(self.hub)], capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual([entry["reason"] for entry in json.loads(done.stdout)["promotion_requested"]], ["promotion_refused"])
        # Swift's JSONEncoder omits `applied_hash` when nil; the reconciler must treat an absent key as no text change.
        omitted = {k: v for k, v in self.approval("Decide").items() if k != "applied_hash"}
        approved = subprocess.run(command + [str(self.hub), "--approvals-stdin"], input=json.dumps([omitted]), capture_output=True, text=True)
        self.assertEqual(len(json.loads(approved.stdout)["applied"]), 1, approved.stderr)
        for invalid in ("", "{}", "[1]", '[{"title": "x"}]'):
            refused = subprocess.run(command + [str(self.hub), "--approvals-stdin"], input=invalid, capture_output=True, text=True)
            self.assertEqual((refused.returncode, refused.stdout), (1, ""))
        failed = subprocess.run(command + [str(self.hub / "missing")], capture_output=True, text=True)
        self.assertEqual((failed.returncode, failed.stdout), (1, ""))
        escaping = subprocess.run(command + [str(self.hub), "--hub-inbox", "../x"], capture_output=True, text=True)
        self.assertEqual(escaping.returncode, 1)


if __name__ == "__main__":
    unittest.main()
