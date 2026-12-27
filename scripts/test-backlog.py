#!/usr/bin/env python3
"""Offline tests of the backlog contract in ChatDirectoryRuntime/backlog.py: statuses, keys, updates and the entry point of the app."""
import argparse
import ast
import contextlib
import hashlib
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "ChatDirectoryRuntime/backlog.py"
SERVER = SCRIPT.with_name("server.py")
spec = importlib.util.spec_from_file_location("backlog", SCRIPT)
backlog = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backlog)
STATUSES = ["raw", "needs_decision", "waiting_external", "ready", "deferred"]
PROJECT_ID = "6F1C2A10-0000-4000-8000-000000000001"


class BacklogTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(os.path.realpath(folder.name))
        self.project = self.root / "demo"
        self.project.mkdir()
        self.file = self.project / "BACKLOG.md"

    def options(self, hub=False, inbox=False, writes=True, project=None):
        options = argparse.Namespace(backlog_project=str(project or self.project), backlog_project_name="demo", backlog_project_id=PROJECT_ID, backlog_hub=None,
                                     backlog_hub_file=None, backlog_hub_inbox=None, backlog_allow_writes=writes, chat="c1", root=None, snapshot=None)
        if hub:
            options.backlog_hub = str(self.root / "hub")
            options.backlog_hub_inbox = "inbox" if inbox else None
        return options

    def write_hub(self, *lines):
        (self.root / "hub/inbox").mkdir(parents=True, exist_ok=True)
        path = self.root / "hub/BACKLOG.md"
        path.write_text("### demo\n" + "\n".join(lines) + "\n### other\n- [ ] **Other** [raw]\n", encoding="utf-8")
        return path

    def items(self, source="local", options=None, **arguments):
        return backlog.list_backlog(options or self.options(), {"source": source, **arguments})[source]["items"]

    def update(self, options=None, allow_promotion=False, **arguments):
        return backlog.update_backlog_item(options or self.options(), arguments, allow_promotion=allow_promotion)

    def refused(self, code=None, **arguments):
        before = self.file.read_bytes() if self.file.exists() else None
        with self.assertRaises(ValueError) as caught:
            self.update(**arguments)
        self.assertEqual(getattr(caught.exception, "code", None), code, caught.exception)
        self.assertEqual(self.file.read_bytes() if self.file.exists() else None, before)

    # Parsing and keys

    def test_five_statuses_filter_and_an_untagged_item_has_none(self):
        self.file.write_text("\n".join(f"- [ ] **Item {s}** [{s.upper()}] [heavy] — text [{s}] end" for s in STATUSES)
                             + "\n- [ ] **Untagged** — text\n- [ ] Plain title [deferred] [light] — why\n", encoding="utf-8")
        rows = self.items()
        self.assertEqual([r["readiness"] for r in rows], STATUSES + [None, "deferred"])
        self.assertEqual((rows[0]["title"], rows[0]["details"], rows[0]["effort"]), ("Item raw", "text end", "heavy"))
        self.assertEqual((rows[6]["title"], rows[6]["details"], rows[6]["effort"]), ("Plain title", "why", "light"))
        for status in STATUSES:
            self.assertEqual({r["readiness"] for r in self.items(status=status)}, {status})
        with self.assertRaises(ValueError):
            self.items(status="blocked")

    def test_the_status_of_a_bold_item_is_the_tag_after_its_title(self):
        self.file.write_text("- [ ] **Support [ready] tags** [needs_decision] — also [raw]\n", encoding="utf-8")
        self.assertEqual(self.items()[0]["readiness"], "needs_decision")

    def test_keys_are_length_prefixed_and_ignore_the_status(self):
        def digest(*parts):
            return hashlib.sha256(b"".join(f"{len(p.encode())}:".encode() + p.encode() for p in parts)).hexdigest()
        self.assertEqual(backlog._length_prefixed_hash(["ab", "c"]), digest("ab", "c"))
        self.assertNotEqual(backlog._length_prefixed_hash(["ab", "c"]), backlog._length_prefixed_hash(["a", "bc"]))
        self.assertEqual(backlog.compute_item_key(" ID ", "Local", None, "Задача  Один"), digest("id", "local", "", "задача один"))
        self.assertEqual(backlog.compute_content_hash("A [RAW] b", " x\n[needs_decision] y"), digest("a b", "x y"))
        hashes = set()
        for tag in [""] + [f" [{s}]" for s in STATUSES]:
            self.file.write_text(f"## Work\n- [ ] **Fix login**{tag} — on retry _(added 2026-12-01)_\n", encoding="utf-8")
            row = self.items()[0]
            hashes.add((row["item_key"], row["content_hash"]))
        self.assertEqual(hashes, {(digest(PROJECT_ID.lower(), "local", "work", "fix login"), digest("fix login", "on retry"))})
        short = self.items(view="short")[0]
        self.assertEqual((short["content_hash"], "item_key" in short), (row["content_hash"], False))

    def test_duplicate_titles_are_marked_and_cannot_be_updated(self):
        self.file.write_text("## A\n- [ ] **Same** [raw] — one\n- [ ] **same** [raw] — two\n- [x] **Once**\n- [ ] **Once** [raw]\n## B\n- [ ] **Same** [raw]\n", encoding="utf-8")
        self.assertEqual([r.get("duplicate_title") for r in self.items()], [True, True, None, None])
        self.refused("ambiguous", item="Same", status="deferred")
        self.update(item="Once", status="deferred")

    # Direct updates

    def test_an_update_keeps_the_rest_of_the_line_and_file(self):
        self.file.write_text("# B\r\n- [ ] **One** [raw] [heavy] — first _(добавлено 2026-12-01)_\r\n\r\n* [ ] Two — second _(added 2026-12-02)_\n- [ ] **Three** [light]\n- [ ] Four", encoding="utf-8", newline="")
        os.chmod(self.file, 0o600)
        first = self.update(item="One", status="needs_decision", details_append="more\ntext [ready] _(added 2020-01-01)_")
        self.assertEqual((first["mode"], first["status"], first["previous_status"], first["file"]), ("direct", "needs_decision", "raw", "BACKLOG.md"))
        self.assertNotEqual(first["content_hash"], first["previous_content_hash"])
        self.update(item="Two", status="deferred")
        self.update(item="Three", status="waiting_external", details_append="vendor")
        last = self.update(item="Four", status="ready")
        self.assertEqual(last["content_hash"], last["previous_content_hash"])
        self.assertEqual(self.file.read_bytes().decode(),
                         "# B\r\n- [ ] **One** [needs_decision] [heavy] — first more text ready 2020-01-01 _(добавлено 2026-12-01)_\r\n\r\n"
                         "* [ ] Two [deferred] — second _(added 2026-12-02)_\n- [ ] **Three** [waiting_external] [light] — vendor\n- [ ] Four [ready]")
        rows = self.items()
        self.assertEqual([(r["readiness"], r["effort"]) for r in rows], [("needs_decision", "heavy"), ("deferred", None), ("waiting_external", "light"), ("ready", None)])
        self.assertEqual((rows[0]["content_hash"], rows[0]["item_key"]), (first["content_hash"], first["item_key"]))
        self.assertEqual(os.stat(self.file).st_mode & 0o777, 0o600)
        self.assertEqual([p.name for p in self.project.iterdir()], ["BACKLOG.md"])

    def test_a_changed_item_is_not_overwritten(self):
        self.file.write_text("- [ ] **One** [raw] — first\n", encoding="utf-8")
        seen = self.items()[0]["content_hash"]
        self.file.write_text("- [ ] **One** [raw] — first, edited\n", encoding="utf-8")
        self.refused("conflict", item="One", status="ready", expected_content_hash=seen)
        self.update(item="One", status="ready", expected_content_hash=self.items()[0]["content_hash"])

    def test_the_item_is_read_again_under_the_lock(self):
        self.file.write_text("- [ ] **One** [raw]\n", encoding="utf-8")
        original = backlog._exclusive_file_lock
        self.addCleanup(setattr, backlog, "_exclusive_file_lock", original)
        for text, code in (("- [ ] **One** [needs_decision]\n", "promotion_refused"), ("- [ ] **One more** [raw]\n", "conflict"), ("- [x] **One** [raw]\n", "conflict")):
            @contextlib.contextmanager
            def edited_before_the_lock(path):
                with original(path):
                    self.file.write_text(text, encoding="utf-8")
                    yield
            self.file.write_text("- [ ] **One** [raw]\n", encoding="utf-8")
            backlog._exclusive_file_lock = edited_before_the_lock
            with self.assertRaises(backlog.BacklogUpdateError) as caught:
                self.update(item="One", status="ready")
            self.assertEqual((caught.exception.code, self.file.read_text(encoding="utf-8")), (code, text))

    def test_only_the_app_moves_needs_decision_to_ready(self):
        self.file.write_text("- [ ] **One** [needs_decision]\n", encoding="utf-8")
        self.refused("promotion_refused", item="One", status="ready")
        for status in ("deferred", "needs_decision", "waiting_external", "needs_decision"):
            self.update(item="One", status=status)
        self.assertEqual(self.update(item="One", status="ready", allow_promotion=True)["status"], "ready")

    def test_invalid_updates_write_nothing(self):
        self.file.write_text("- [ ] **One** [raw]\n", encoding="utf-8")
        for bad in ({}, {"status": "done"}, {"status": ["raw"]}, {"details_append": " "}, {"status": "raw", "path": "/etc"}, {"status": "raw", "allow_promotion": True},
                    {"status": "raw", "expected_content_hash": "abc"}, {"status": "raw", "source": "all"}, {"status": "raw", "source": "hub"}):
            with self.subTest(bad=bad), self.assertRaises((ValueError, TypeError)):
                backlog.update_backlog_item(self.options(), {"item": "One", **bad})
        self.refused("not_found", item="Missing", status="raw")
        with self.assertRaises(ValueError):
            self.update(options=self.options(writes=False), item="One", status="raw")
        self.assertEqual(self.file.read_text(encoding="utf-8"), "- [ ] **One** [raw]\n")

    def test_a_symlinked_backlog_is_refused(self):
        outside = self.root / "outside.md"
        outside.write_text("- [ ] **One** [raw]\n", encoding="utf-8")
        self.file.symlink_to(outside)
        with self.assertRaises(ValueError):
            self.update(item="One", status="ready")
        self.assertEqual(outside.read_text(encoding="utf-8"), "- [ ] **One** [raw]\n")

    # Hub

    def test_a_hub_without_an_inbox_is_edited_in_place(self):
        path = self.write_hub("- [ ] **One** [raw]")
        self.assertEqual(self.update(options=self.options(hub=True), item="One", status="deferred")["mode"], "direct")
        self.assertIn("**One** [deferred]", path.read_text(encoding="utf-8"))
        with self.assertRaises(ValueError):
            self.update(options=self.options(hub=True), item="Other", status="deferred")
        self.update(options=self.options(hub=True), item="Other", status="deferred", project="other")

    def test_a_hub_with_an_inbox_gets_a_note(self):
        path = self.write_hub("- [ ] **One** [needs_decision] — text", "- [ ] **Twin**", "- [ ] **Twin**")
        options, before = self.options(hub=True, inbox=True), path.read_bytes()
        row = self.items("hub", options)[0]
        for code, arguments in (("promotion_refused", {"item": "One", "status": "ready"}), ("ambiguous", {"item": "Twin", "status": "raw"}),
                                ("conflict", {"item": "One", "status": "raw", "expected_content_hash": "0" * 64}),
                                ("not_found", {"item": "Unknown", "status": "ready"})):
            with self.assertRaises(backlog.BacklogUpdateError) as caught:
                self.update(options=options, **arguments)
            self.assertEqual(caught.exception.code, code)
        self.assertEqual(list((self.root / "hub/inbox").rglob("*.md")), [])
        result = self.update(options=options, allow_promotion=True, item="One", status="ready", details_append="Use OAuth", expected_content_hash=row["content_hash"])
        self.assertEqual((result["mode"], result["content_hash"], result["item_key"]), ("inbox", row["content_hash"], row["item_key"]))
        self.assertEqual(path.read_bytes(), before)
        note = (self.root / "hub" / result["note_file"]).read_text(encoding="utf-8")
        for part in ("mode: send", "Обновить задачу в `BACKLOG.md`: One", "`### demo`", "`[ready]`", "Use OAuth", row["content_hash"]):
            self.assertIn(part, note)
        self.assertIn("-backlog-update-one", result["note_file"])
        listed = backlog.list_backlog(options, {"source": "hub", "view": "short"})["hub"]
        self.assertEqual([(n["action"], n["heading"]) for n in listed["pending_inbox_notes"]], [("update", "One")])
        self.assertFalse(any(i.get("pending_close") for i in listed["items"]))
        # A task that itself still waits in the inbox can get a remark.
        self.assertNotIn("item_key", self.update(options=options, item="Unknown", details_append="Remark"))

    def test_an_item_of_both_backlogs_needs_a_source(self):
        self.file.write_text("- [ ] **One** [raw]\n", encoding="utf-8")
        self.write_hub("- [ ] **One** [raw]")
        options = self.options(hub=True)
        self.refused("ambiguous", options=options, item="One", status="deferred")
        self.assertEqual(self.update(options=options, item="One", status="deferred", source="hub")["source"], "hub")

    def test_new_items_take_every_status(self):
        for status in STATUSES:
            backlog.add_backlog_item(self.options(), {"title": "T " + status, "status": status})
        backlog.add_backlog_item(self.options(), {"title": "Default"})
        self.assertEqual([r["readiness"] for r in self.items()], STATUSES + ["ready"])

    # Entry points

    def host(self, payload, *flags, action="--host-update"):
        return subprocess.run(["/usr/bin/python3", "-I", "-B", str(SCRIPT), action, "--project-dir", str(self.project), "--project-name=demo",
                               "--project-id", PROJECT_ID, *flags], input=json.dumps(payload), capture_output=True, text=True, timeout=30)

    def test_the_app_updates_and_lists_through_the_command_line(self):
        self.file.write_text("- [ ] **Один** [needs_decision]\n", encoding="utf-8")
        refused = self.host({"item": "Один", "status": "ready"})
        self.assertEqual((refused.returncode, refused.stdout, json.loads(refused.stderr)["code"]), (1, "", "promotion_refused"))
        self.assertEqual(json.loads(self.host({"item": "Один", "status": "ready", "allow_promotion": True}, "--allow-promotion").stderr)["code"], "failed")
        done = self.host({"item": "Один", "status": "ready"}, "--allow-promotion")
        self.assertEqual((done.returncode, json.loads(done.stdout)["title"]), (0, "Один"), done.stderr)
        listed = json.loads(self.host({}, action="--host-list").stdout)
        self.assertEqual(listed["local"]["items"][0]["item_key"], json.loads(done.stdout)["item_key"])

    def close(self, payload, *flags):
        """`--host-close`: the answer, or the code of the refusal, which must change no file."""
        before = {p: p.read_bytes() for p in self.root.rglob("*") if p.is_file()}
        done = self.host(payload, *flags, action="--host-close")
        if done.returncode == 0:
            return json.loads(done.stdout)
        self.assertEqual({p: p.read_bytes() for p in self.root.rglob("*") if p.is_file()}, before)
        return json.loads(done.stderr)["code"]

    def test_the_app_closes_a_local_item(self):
        self.file.write_bytes("# B\r\n- [ ] **Один** [ready] — text _(added 2026-12-01)_\r\n\r\n* [ ] **Two** [raw]\n- [ ] Last".encode())
        row = self.items()[0]
        done = self.close({"item": "Один", "resolution": "Published\nabc123", "expected_content_hash": row["content_hash"]})
        self.assertEqual((done["closed"], done["source"], done["mode"], done["file"], done["item_key"], done["content_hash"]),
                         (True, "local", "direct", "BACKLOG.md", row["item_key"], row["content_hash"]))
        text = self.file.read_bytes().decode()
        self.assertRegex(text, r"^# B\r\n- \[x\] \*\*Один\*\* \[ready\] — text _\(added 2026-12-01\)_ — done \d{4}-\d\d-\d\d: Published abc123\r\n\r\n\* \[ \] \*\*Two\*\* \[raw\]\n- \[ \] Last$")
        self.assertEqual(self.close({"item": "Last"})["entry"], "- [x] Last")
        self.assertEqual([r["title"] for r in self.items()], ["Two"])
        self.assertEqual([p.name for p in self.project.iterdir()], ["BACKLOG.md"])

    def test_the_app_does_not_close_another_item(self):
        self.file.write_text("- [ ] **Fix login** [ready] — Fix\n- [ ] **Twin**\n- [ ] **twin**\n- [x] **Done**\n", encoding="utf-8")
        self.assertEqual(self.close({"item": "Fix login", "expected_content_hash": "0" * 64}), "conflict")
        # Neither a part of a title nor a closed item counts.
        for title in ("Fix", "Done", "Missing"):
            self.assertEqual(self.close({"item": title}), "not_found")
        self.assertEqual(self.close({"item": "Twin"}), "ambiguous")
        for bad in ({}, {"item": "Fix login", "status": "ready"}, {"item": "Fix login", "expected_content_hash": "abc"}, {"item": "Fix login", "source": "hub"}):
            self.assertEqual(self.close(bad), "failed")

    def test_the_item_to_close_is_read_again_under_the_lock(self):
        original, seen = backlog._exclusive_file_lock, backlog.compute_content_hash("One", "text")
        self.addCleanup(setattr, backlog, "_exclusive_file_lock", original)
        for text in ("- [ ] **One** — edited\n", "- [x] **One** — text\n", ""):
            @contextlib.contextmanager
            def edited_before_the_lock(path):
                with original(path):
                    self.file.write_text(text, encoding="utf-8")
                    yield
            self.file.write_text("- [ ] **One** — text\n", encoding="utf-8")
            backlog._exclusive_file_lock = edited_before_the_lock
            with self.assertRaises(backlog.BacklogUpdateError) as caught:
                backlog.host_close_backlog_item(self.options(), {"item": "One", "expected_content_hash": seen})
            self.assertEqual((caught.exception.code, self.file.read_text(encoding="utf-8")), ("conflict", text))

    def test_the_app_closes_a_hub_item(self):
        path = self.write_hub("- [ ] **One** [ready] — text", "- [ ] **Two** [ready]")
        hub, before = ("--hub-dir", str(self.root / "hub")), path.read_bytes()
        key = backlog.compute_content_hash("One", "text")
        self.assertEqual(self.close({"item": "One", "expected_content_hash": "0" * 64}, *hub, "--hub-inbox=inbox"), "conflict")
        self.assertEqual(self.close({"item": "Other"}, *hub, "--hub-inbox=inbox"), "not_found")
        noted = self.close({"item": "One", "resolution": "Published abc", "expected_content_hash": key}, *hub, "--hub-inbox=inbox")
        self.assertEqual((noted["source"], noted["mode"], path.read_bytes()), ("hub", "inbox", before))
        note = (self.root / "hub" / noted["note_file"]).read_text(encoding="utf-8")
        for part in ("Закрыть задачу в `BACKLOG.md`: One", "`### demo`", "Published abc", key):
            self.assertIn(part, note)
        items = self.items("hub", self.options(hub=True, inbox=True))
        self.assertEqual([i.get("pending_close") for i in items], [True, None])
        done = self.close({"item": "Two", "source": "hub"}, *hub)
        self.assertEqual((done["mode"], done["file"], done["section"]), ("direct", "BACKLOG.md", "demo"))
        self.assertIn("- [x] **Two** [ready]\n### other\n", path.read_text(encoding="utf-8"))
        self.file.write_text("- [ ] **One**\n", encoding="utf-8")
        self.assertEqual(self.close({"item": "One"}, *hub), "ambiguous")
        self.assertEqual(self.close({"item": "One", "source": "local"}, *hub)["source"], "local")

    def test_an_agent_cannot_promote_through_the_server(self):
        self.file.write_text("- [ ] **One** [needs_decision]\n", encoding="utf-8")
        calls = [{"item": "One", "status": "ready"}, {"item": "One", "status": "ready", "allow_promotion": True}, {"item": "One", "status": "deferred"}]
        requests = [{"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": "update_backlog_item", "arguments": a}} for i, a in enumerate(calls)]
        def serve(*flags):
            process = subprocess.run(["/usr/bin/python3", "-I", "-B", str(SERVER), "--backlog-project", str(self.project), *flags],
                                     input="".join(json.dumps(r) + "\n" for r in requests), capture_output=True, text=True, timeout=30)
            return [bool(json.loads(line)["result"].get("isError")) for line in process.stdout.splitlines()]
        self.assertEqual(serve(), [True, True, True])
        self.assertEqual(serve("--backlog-allow-writes"), [True, True, False])
        self.assertIn("[deferred]", self.file.read_text(encoding="utf-8"))

    def test_the_module_never_touches_a_database(self):
        text = SCRIPT.read_text(encoding="utf-8")
        imported = {alias.name for node in ast.walk(ast.parse(text)) if isinstance(node, ast.Import) for alias in node.names}
        self.assertNotIn("sqlite3", imported)
        self.assertNotIn(".sqlite", text)
        # Neither do the modules that a close loads.
        self.file.write_text("- [ ] **One**\n", encoding="utf-8")
        code = ("import runpy, sys\nsys.addaudithook(lambda event, _: sys.exit('database') if event.startswith('sqlite3.') else None)\n"
                "sys.argv = sys.argv[1:]\nrunpy.run_path(sys.argv[0], run_name='__main__')")
        done = subprocess.run(["/usr/bin/python3", "-I", "-B", "-c", code, str(SCRIPT), "--host-close", "--project-dir", str(self.project), "--project-id", PROJECT_ID],
                              input='{"item": "One"}', capture_output=True, text=True, timeout=30)
        self.assertEqual((done.returncode, self.file.read_text(encoding="utf-8")), (0, "- [x] **One**\n"), done.stderr)


if __name__ == "__main__":
    unittest.main()
