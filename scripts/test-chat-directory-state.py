#!/usr/bin/env python3
"""Unit tests for modular ChatDirectoryRuntime (Phases 1-3): fail-soft loading, data_version cache,
zero bytecode, chat tool upgrades, UTF-8 observation budget, and --app-state read-only state tools.
"""
import hashlib
import importlib.util
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
import zlib
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent.parent
RUNTIME_DIR = ROOT / "ChatDirectoryRuntime"
PYTHON = "/usr/bin/python3"


def run_mcp(server_path, arguments, requests, env=None):
    payload = "\n".join(json.dumps(req, ensure_ascii=False) for req in requests) + "\n"
    proc = subprocess.run(
        [PYTHON, "-I", str(server_path), *arguments],
        input=payload,
        text=True,
        capture_output=True,
        env=env,
        timeout=15,
        check=True,
    )
    replies = {}
    for line in proc.stdout.splitlines():
        if not line.strip():
            continue
        item = json.loads(line)
        if "id" in item:
            replies[item["id"]] = item
    return replies, proc.stderr


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def create_metadata_db(path, app_state, extra_rows=None):
    conn = sqlite3.connect(str(path))
    try:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB NOT NULL)")
        conn.execute("INSERT INTO state VALUES ('app', ?)", [json.dumps(app_state, ensure_ascii=False)])
        for k, v in (extra_rows or {}).items():
            conn.execute("INSERT INTO state VALUES (?, ?)", [k, json.dumps(v, ensure_ascii=False)])
        conn.commit()
    finally:
        conn.close()


class Phase1ModularRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def copy_runtime(self):
        dst = self.root / "runtime"
        dst.mkdir()
        for src in RUNTIME_DIR.glob("*.py"):
            shutil.copy2(src, dst / src.name)
        return dst

    def make_host_project(self):
        proj = self.root / "proj"
        exe = proj / "build/Switchboard.app/Contents/MacOS/Switchboard"
        exe.parent.mkdir(parents=True)
        os.close(os.open(exe, os.O_WRONLY | os.O_CREAT, 0o755))
        return proj, exe

    def test_no_pycache_created_without_dash_B(self):
        runtime = self.copy_runtime()
        data = self.root / "data"
        data.mkdir()
        snap = data / "chat-directory.json"
        snap.write_text(json.dumps({"generatedAt": "2026-12-19T10:00:00Z", "chats": []}), encoding="utf-8")
        create_metadata_db(data / "metadata.sqlite", {"projects": [], "chats": []})
        replies, _ = run_mcp(
            runtime / "server.py",
            ["--snapshot", str(snap), "--chat", "own", "--root", str(data)],
            [
                {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "list_chats", "arguments": {}}},
            ],
        )
        self.assertIn("serverInfo", replies[1]["result"])
        self.assertFalse(replies[3]["result"].get("isError"))
        self.assertEqual(list(runtime.rglob("__pycache__")), [])
        self.assertEqual(list(runtime.rglob("*.pyc")), [])

    def test_fail_soft_on_broken_and_missing_siblings(self):
        for broken_target, mode in [
            ("_common.py", "syntax"),
            ("_common.py", "missing"),
            ("chats.py", "syntax"),
            ("chats.py", "missing"),
        ]:
            with self.subTest(target=broken_target, mode=mode):
                runtime = self.root / f"rt_{broken_target}_{mode}"
                runtime.mkdir()
                for src in RUNTIME_DIR.glob("*.py"):
                    shutil.copy2(src, runtime / src.name)
                target_file = runtime / broken_target
                if mode == "missing":
                    target_file.unlink()
                else:
                    target_file.write_text("def broken(:\n    pass\n", encoding="utf-8")

                proj, exe = self.make_host_project() if not (self.root / "proj").exists() else (
                    self.root / "proj", self.root / "proj/build/Switchboard.app/Contents/MacOS/Switchboard"
                )
                data = self.root / f"data_{broken_target}_{mode}"
                data.mkdir()
                snap = data / "chat-directory.json"
                snap.write_text(json.dumps({"generatedAt": "2026-12-19T10:00:00Z", "chats": [], "projects": [{"id": "p1", "name": "demo"}]}), encoding="utf-8")
                create_metadata_db(data / "metadata.sqlite", {"projects": [{"id": "p1", "name": "demo"}], "chats": []})
                inbox = data / "handoff-inbox"

                args = [
                    "--snapshot", str(snap),
                    "--chat", "own-chat",
                    "--root", str(data),
                    "--diagnostics-project", str(proj),
                    "--host-app", str(exe),
                    "--log-subsystem", "local.daniil.switchboard",
                    "--handoff-inbox", str(inbox),
                ]
                reqs = [
                    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "list_chats", "arguments": {}}},
                    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": "11111111-1111-1111-1111-111111111111"}}},
                    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "project_diagnostics", "arguments": {"operation": "load"}}},
                    {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "list_projects", "arguments": {}}},
                    {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "app_log", "arguments": {"minutes": 0}}},
                    {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "request_app_restart", "arguments": {"unexpected": 1}}},
                ]
                replies, _ = run_mcp(runtime / "server.py", args, reqs)
                self.assertEqual(replies[1]["result"]["serverInfo"]["name"], "switchboard_chats")
                tool_names = [t["name"] for t in replies[2]["result"]["tools"]]
                self.assertIn("request_app_restart", tool_names)
                self.assertIn("app_log", tool_names)
                self.assertIn("project_diagnostics", tool_names)
                # Broken/missing sibling calls fail soft with isError=True and never kill the server.
                self.assertTrue(replies[3]["result"].get("isError"))
                self.assertTrue(replies[4]["result"].get("isError"))
                # Autonomous host & handoff tools continue working in the same server process!
                self.assertFalse(replies[5]["result"].get("isError"))
                self.assertIn("cores", json.loads(replies[5]["result"]["content"][0]["text"]))
                self.assertFalse(replies[6]["result"].get("isError"))
                self.assertEqual(json.loads(replies[6]["result"]["content"][0]["text"])["projects"][0]["name"], "demo")
                # Validation errors on host tools still respond cleanly (proves autonomous dispatch).
                self.assertTrue(replies[7]["result"].get("isError"))
                self.assertIn("minutes", replies[7]["result"]["content"][0]["text"])
                self.assertTrue(replies[8]["result"].get("isError"))
                self.assertIn("No arguments", replies[8]["result"]["content"][0]["text"])

    def test_data_version_cache_refreshes_on_external_commit_and_file_replacement(self):
        common = load_module("_test_common_p1", RUNTIME_DIR / "_common.py")
        db_path = self.root / "metadata.sqlite"
        create_metadata_db(db_path, {"version": 1, "projects": [{"id": "p1", "name": "v1"}], "chats": []})
        ctx = common.RuntimeContext(root=str(self.root))
        self.addCleanup(ctx.close)

        first = ctx.load_app_state()
        self.assertEqual(first["projects"][0]["name"], "v1")
        # Second read hits the cache on the exact same connection.
        second = ctx.load_app_state()
        self.assertIs(first, second)

        # External writer commits an update -> PRAGMA data_version increments on the same RO connection.
        writer = sqlite3.connect(str(db_path))
        try:
            writer.execute("UPDATE state SET value = ? WHERE key = 'app'", [json.dumps({"version": 2, "projects": [{"id": "p1", "name": "v2"}], "chats": []})])
            writer.commit()
        finally:
            writer.close()

        third = ctx.load_app_state()
        self.assertEqual(third["projects"][0]["name"], "v2")
        self.assertIsNot(third, first)

        # Atomic file replacement (new inode) also refreshes cleanly.
        tmp_db = self.root / "metadata.new.sqlite"
        conn_new = sqlite3.connect(str(tmp_db))
        try:
            conn_new.execute("CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB NOT NULL)")
            conn_new.execute("INSERT INTO state VALUES ('app', ?)", [json.dumps({"version": 3, "projects": [{"id": "p1", "name": "v3"}], "chats": []})])
            conn_new.commit()
        finally:
            conn_new.close()
        for sidecar in (Path(str(db_path) + "-wal"), Path(str(db_path) + "-shm")):
            if sidecar.exists():
                sidecar.unlink()
        os.replace(tmp_db, db_path)
        fourth = ctx.load_app_state()
        self.assertEqual(fourth["projects"][0]["name"], "v3")

        # Read-only enforcement: PRAGMA query_only=ON refuses writes.
        conn = ctx.connect_ro(db_path)
        with self.assertRaises(sqlite3.OperationalError):
            conn.execute("CREATE TABLE forbidden (x INT)")


def create_chat_index_db(path, chats, messages, origin=False):
    """`origin` adds the column of schema 4; the rows of `messages` then carry it last."""
    conn = sqlite3.connect(str(path))
    try:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        conn.execute(
            "CREATE TABLE chats (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, project TEXT NOT NULL, "
            "project_path TEXT NOT NULL, title TEXT NOT NULL, agent TEXT NOT NULL, archived INTEGER NOT NULL, "
            "updated REAL NOT NULL, summary TEXT NOT NULL, content_updated REAL NOT NULL, started REAL NOT NULL, "
            "message_count INTEGER NOT NULL, first_request TEXT NOT NULL)"
        )
        conn.execute(
            "CREATE VIRTUAL TABLE messages USING fts5(chat_id UNINDEXED, position UNINDEXED, role UNINDEXED, "
            "date UNINDEXED, text, " + ("origin UNINDEXED, " if origin else "") + "tokenize='unicode61 remove_diacritics 2')"
        )
        conn.execute("INSERT INTO meta VALUES ('schema', ?)", ["4" if origin else "3"])
        for row in chats:
            conn.execute("INSERT INTO chats VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)", row)
        for row in messages:
            conn.execute("INSERT INTO messages VALUES (" + ",".join("?" * len(row)) + ")", row)
        conn.commit()
    finally:
        conn.close()


def deflated(value):
    packer = zlib.compressobj(9, zlib.DEFLATED, -15)
    return b"\x01" + packer.compress(json.dumps(value, ensure_ascii=False).encode("utf-8")) + packer.flush()


class StorageFormatTests(unittest.TestCase):
    """identityVersion 3 (`chats` table) and 0x01 + raw deflate values; formats of a newer app are errors, not empty chats."""
    FIRST, SECOND = "11111111-1111-4111-8111-111111111111", "22222222-2222-4222-8222-222222222222"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.db_path = self.root / "metadata.sqlite"
        self.common = load_module("_test_common_storage", RUNTIME_DIR / "_common.py")

    def create(self, version=3, rows=(), app=None):
        create_metadata_db(self.db_path, app or {"identityVersion": version, "projects": [{"id": "p1", "name": "demo"}], "chats": []})
        conn = sqlite3.connect(str(self.db_path))
        try:
            conn.execute("CREATE TABLE chats (id TEXT PRIMARY KEY, insertion_seq INTEGER NOT NULL, payload BLOB NOT NULL)")
            for sequence, chat in ((8, self.SECOND), (3, self.FIRST)):
                conn.execute("INSERT INTO chats VALUES (?, ?, ?)",
                             [chat, sequence, json.dumps({"id": chat, "projectID": "p1", "title": f"Chat {sequence}"}).encode()])
            conn.executemany("INSERT INTO state VALUES (?, ?)", rows)
            conn.commit()
        finally:
            conn.close()

    def execute(self, sql, *values):
        conn = sqlite3.connect(str(self.db_path))
        try:
            conn.execute(sql, values)
            conn.commit()
        finally:
            conn.close()

    def context(self):
        ctx = self.common.RuntimeContext(root=str(self.root))
        self.addCleanup(ctx.close)
        return ctx

    def inspect(self, wanted, *extra):
        snap = self.root / "chat-directory.json"
        snap.write_text(json.dumps({"generatedAt": "2026-12-31T10:00:00Z", "chats": []}), encoding="utf-8")
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--snapshot", str(snap), "--root", str(self.root), "--chat", "own", *extra], [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": wanted}}}])
        result = replies[1]["result"]
        return bool(result.get("isError")), result["content"][0]["text"]

    def test_blob_decoding_is_strict_and_bounded(self):
        decode = self.common.decode_state_blob
        value = {"items": ["Привет"] * 5000}
        packed = deflated(value)
        self.assertEqual(json.loads(decode(packed)), value)
        self.assertEqual(json.loads(decode(json.dumps(value))), value)
        self.assertEqual(json.loads(decode(b" \n[1]")), [1])
        for bad in (b"", b"\x01", b"\x02{}", packed[:-1], packed[:40], packed + b"\0", b"\x01\xff\xff\xff", b"text", None):
            with self.subTest(bad=(bad or b"")[:8]), self.assertRaises(self.common.StoreError) as raised:
                decode(bad)
            self.assertEqual(raised.exception.code, "unsupported_format")
        size = len(json.dumps(value, ensure_ascii=False).encode("utf-8"))
        self.common.MAX_DECODED_BLOB_BYTES = size
        self.assertEqual(len(decode(packed)), size)
        self.common.MAX_DECODED_BLOB_BYTES = size - 1
        with self.assertRaisesRegex(self.common.StoreError, "maximum supported size"):
            decode(packed)

    def test_app_state_joins_the_chat_table_in_one_transaction(self):
        self.create()
        ctx = self.context()
        statements = []
        conn = ctx.connect_ro(self.db_path)
        conn.set_trace_callback(statements.append)
        self.assertEqual([chat["title"] for chat in ctx.load_app_state()["chats"]], ["Chat 3", "Chat 8"])
        self.assertFalse(conn.in_transaction)
        begin, commit = statements.index("BEGIN"), statements.index("COMMIT")
        reads = [index for index, sql in enumerate(statements) if sql.startswith("SELECT")]
        self.assertEqual(len(reads), 2)
        self.assertTrue(all(begin < index < commit for index in reads))
        # A change of one chat row alone refreshes the cache.
        self.execute("UPDATE chats SET payload = ? WHERE id = ?", json.dumps({"id": self.FIRST, "title": "Renamed"}).encode(), self.FIRST)
        self.assertEqual(ctx.load_app_state()["chats"][0]["title"], "Renamed")
        self.execute("DROP TABLE chats")
        with self.assertRaises(self.common.StoreError) as raised:
            ctx.load_app_state()
        self.assertEqual(raised.exception.code, "corrupt")

    def test_inspect_chat_reads_a_compressed_transcript_of_a_version_3_store(self):
        self.create(rows=[("transcript:" + self.FIRST, deflated({"items": [{"id": "u", "kind": "user", "text": "Сжатый вопрос"}]}))])
        for wanted in (self.FIRST, self.FIRST[:8]):
            failed, text = self.inspect(wanted)
            self.assertFalse(failed, text)
            view = json.loads(text)
            self.assertEqual((view["title"], view["project"]), ("Chat 3", "demo"))
            self.assertEqual([event["text"] for event in view["transcript_events"]], ["Сжатый вопрос"])

    def test_unsupported_formats_and_versions_reach_the_caller(self):
        self.create(rows=[("transcript:" + self.FIRST, b"\x02new"), ("transcript:" + self.SECOND, deflated({"items": []})[:-1])])
        for wanted in (self.FIRST, self.SECOND):
            failed, text = self.inspect(wanted)
            self.assertTrue(failed, text)
            self.assertIn("unsupported_format", text)
        self.execute("UPDATE chats SET payload = ? WHERE id = ?", b"\x02", self.SECOND)
        self.assertIn("unsupported_format", self.inspect(self.FIRST)[1])
        self.execute("UPDATE state SET value = ? WHERE key = 'app'", json.dumps({"identityVersion": 4, "projects": [], "chats": []}))
        for wanted in (self.FIRST, self.FIRST[:8]):
            failed, text = self.inspect(wanted)
            self.assertTrue(failed, text)
            self.assertIn("unsupported_version", text)
        with self.assertRaises(self.common.StoreError) as raised:
            self.context().state_value("app")
        self.assertEqual(raised.exception.code, "unsupported_version")
        # The handoff tools and the project filter of the chat search use the same reader.
        inbox = self.root / "inbox"
        inbox.mkdir(mode=0o700)
        index = self.root / "chat-index.sqlite"
        create_chat_index_db(index, [], [])
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(self.root), "--chat", "own", "--handoff-inbox", str(inbox), "--index", str(index)], [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_projects", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"query": "word", "project": "demo"}}}])
        for reply in replies.values():
            self.assertTrue(reply["result"].get("isError"), reply)
            self.assertIn("unsupported_version", reply["result"]["content"][0]["text"])

    def test_the_history_and_benchmark_scripts_read_the_same_formats(self):
        summary = {"threadID": self.FIRST, "status": "ready", "updatedAt": 0}
        self.create(rows=[("archiveSummary:" + self.FIRST, json.dumps(summary)),
                          ("transcript:" + self.FIRST, deflated({"items": [{"kind": "user", "text": "Packed"}]}))])
        self.execute("UPDATE chats SET payload = ? WHERE id = ?",
                     json.dumps({"id": self.FIRST, "projectID": "p1", "title": "T", "archived": True}), self.FIRST)
        history = load_module("_test_read_summaries", ROOT / "Skills/history-patterns/scripts/read_summaries.py")
        result = history.read(self.db_path)
        self.assertEqual((result["chatCount"], [item["threadID"] for item in result["summaries"]]), (2, [self.FIRST]))
        benchmark = load_module("_test_benchmark_funes", ROOT / "scripts/benchmark-funes-ru-en.py")
        out = self.root / "out"
        out.mkdir()
        self.assertEqual(benchmark.export_sample(self.db_path, out, 5), 1)
        self.assertIn("Packed", (out / f"{self.FIRST}.funes.jsonl").read_text(encoding="utf-8"))
        self.execute("UPDATE state SET value = ? WHERE key LIKE 'transcript:%'", b"\x02")
        with self.assertRaisesRegex(SystemExit, "unsupported_format"):
            benchmark.export_sample(self.db_path, out, 5)
        self.execute("UPDATE chats SET payload = ? WHERE id = ?", b"\x02", self.SECOND)
        with self.assertRaisesRegex(ValueError, "unsupported_format"):
            history.read(self.db_path)
        self.execute("UPDATE state SET value = ? WHERE key = 'app'", json.dumps({"identityVersion": 4}))
        with self.assertRaisesRegex(ValueError, "unsupported_version"):
            history.read(self.db_path)


class Phase2ChatUpgradesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def test_search_chats_agent_project_id_offset_escape_like_and_safe_or(self):
        idx = self.root / "chat-index.sqlite"
        p1, p2 = "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"
        chats = [
            ("c1", p1, "100%_real", "/work/100%_real", "Alpha", "Claude", 0, 1700000300.0, "", 1700000300.0, 1700000000.0, 2, "alpha req"),
            ("c2", p1, "100xreal", "/work/100xreal", "Beta", "Codex", 0, 1700000200.0, "", 1700000200.0, 1700000000.0, 2, "beta req"),
            ("c3", p2, "other", "/work/other", "Gamma", "Antigravity", 1, 1700000100.0, "", 1700000100.0, 1700000000.0, 2, "gamma req"),
            ("c4", p2, "other", "/work/other", "Delta", "Gemini", 0, 1700000050.0, "", 1700000050.0, 1700000000.0, 2, "delta req"),
        ]
        messages = [
            ("c1", 0, "user", 1700000000.0, "apple banana"),
            ("c2", 0, "user", 1700000000.0, "cherry orange"),
            ("c3", 0, "user", 1700000000.0, "mango papaya"),
            ("c4", 0, "user", 1700000000.0, "apple kiwi"),
        ]
        create_chat_index_db(idx, chats, messages)
        args = ["--index", str(idx), "--chat", "own"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"agent": "claude-code"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"agent": "agy"}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"project": "100%_"}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"project_id": p2.upper()}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"query": "apple banana OR mango"}}},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"query": 'foo" OR 1=1 -- NEAR/3 title:secret NOT (a)'}}},
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"limit": 2, "offset": 0}}},
            {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"limit": 2, "offset": 2}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        res = {k: json.loads(v["result"]["content"][0]["text"]) for k, v in replies.items()}
        self.assertEqual([c["chat_id"] for c in res[1]["chats"]], ["c1"])
        self.assertEqual([c["chat_id"] for c in res[2]["chats"]], ["c3"])
        # LIKE escaping matches literal 100%_real and NOT 100xreal.
        self.assertEqual([c["chat_id"] for c in res[3]["chats"]], ["c1"])
        self.assertEqual([c["chat_id"] for c in res[4]["chats"]], ["c3", "c4"])
        # Safe uppercase OR matches ("apple"* "banana"*) OR ("mango"*) -> c1 & c3, NOT c4.
        self.assertEqual(set(c["chat_id"] for c in res[5]["chats"]), {"c1", "c3"})
        # FTS5 injection string does not raise syntax error.
        self.assertFalse(replies[6]["result"].get("isError"))
        # Offset pagination to exhaustion without gaps or dupes.
        self.assertEqual([c["chat_id"] for c in res[7]["chats"]], ["c1", "c2"])
        self.assertEqual(res[7]["next_offset"], 2)
        self.assertEqual([c["chat_id"] for c in res[8]["chats"]], ["c3", "c4"])
        self.assertIsNone(res[8]["next_offset"])

    def test_resolve_uses_btree_range_scan_and_mobile_prefix(self):
        db_path = self.root / "metadata.sqlite"
        cid = "mobile:bbf444b7-757a-4b88-a0e3-942b38f0c779"
        turn_id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        create_metadata_db(
            db_path,
            {"projects": [{"id": "p1", "name": "job-search", "path": "/p"}],
             "chats": [{"id": cid, "title": "Mobile", "projectID": "p1", "updated": 815741411}]},
            extra_rows={f"timing:{cid}": {turn_id: {"startedAt": 815741400, "completedAt": 815741411}}},
        )
        conn = sqlite3.connect(str(db_path))
        try:
            plan = conn.execute(
                "EXPLAIN QUERY PLAN SELECT key FROM state WHERE key >= 'timing:' AND key < 'timing;' AND value LIKE ? ESCAPE '\\' LIMIT 1",
                [f"%{turn_id}%"],
            ).fetchall()
            self.assertTrue(any("SEARCH state USING INDEX" in str(r) for r in plan), plan)
        finally:
            conn.close()

        replies, _ = run_mcp(
            RUNTIME_DIR / "server.py",
            ["--root", str(self.root), "--chat", "own"],
            [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": "bbf444b7-757a-4b88-a0e3-942b38f0c779"}}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": turn_id}}},
            ],
        )
        r1 = json.loads(replies[1]["result"]["content"][0]["text"])
        r2 = json.loads(replies[2]["result"]["content"][0]["text"])
        self.assertEqual(r1["chat_id"], cid)
        self.assertEqual(r1["matched_as"], "chat")
        self.assertEqual(r2["chat_id"], cid)
        self.assertEqual(r2["matched_as"], "turn")

    def test_inspect_chat_accepts_unambiguous_id_prefixes(self):
        first, second = "6E6702AA-4510-4252-88FF-DCC353C5E4E8", "web:6e6702aa-9999-4252-88ff-dcc353c5e4e8"
        create_metadata_db(self.root / "metadata.sqlite", {"projects": [], "chats": [{"id": first}, {"id": second}, {"id": "abcdef12-0000-4252-88ff-dcc353c5e4e8"}]})
        references = self.root / "references.json"
        references.write_text(json.dumps({"chats": [first]}), encoding="utf-8")

        def inspect(wanted, *extra):
            replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(self.root), "--chat", "own", *extra], [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": wanted}}}])
            result = replies[1]["result"]
            text = result["content"][0]["text"]
            return text if result.get("isError") else json.loads(text)["chat_id"]

        self.assertEqual(inspect("6e6702aa-4"), first)
        self.assertEqual(inspect("switchboard-chat:web:6E6702AA"), second)
        ambiguous = inspect("6e6702aa")
        self.assertIn(first, ambiguous)
        self.assertIn(second, ambiguous)
        self.assertIn("Give a chat ID", inspect("6e6702a"))
        self.assertIn("No Switchboard chat", inspect("00000000"))
        # A restricted caller neither reaches nor learns of the chats it may not inspect.
        limited = ("--references", str(references))
        self.assertEqual(inspect("6e6702aa", *limited), first)
        self.assertIn("may inspect only", inspect("abcdef12", *limited))

    def test_inspect_chat_kinds_query_raw_cursor_and_cyrillic_9000_byte_budget(self):
        cid = "6E6702AA-4510-4252-88FF-DCC353C5E4E8"
        sid = "12345678-1234-1234-1234-1234567890ab"
        create_metadata_db(
            self.root / "metadata.sqlite",
            {"projects": [{"id": "p1", "name": "switchboard", "path": "/p"}],
             "chats": [{"id": cid, "title": "Тест кириллицы", "projectID": "p1", "updated": 815741411,
                        "nativeSession": {"nativeID": sid, "connection": {"agent": "claude-code", "id": "c"}}}]},
        )
        folder = self.root / "claude/projects/-p"
        folder.mkdir(parents=True)
        # 12 raw events: alternating assistant (heavy Cyrillic) and tool_call/tool_result.
        lines = []
        for i in range(6):
            lines.append({"type": "assistant", "timestamp": f"2026-12-10T10:0{i}:00Z",
                          "message": {"content": [{"type": "text", "text": f"Ответ #{i}: " + ("Кириллица " * 140)}]}})
            lines.append({"type": "assistant", "timestamp": f"2026-12-10T10:0{i}:30Z",
                          "message": {"content": [{"type": "tool_use", "id": f"t{i}", "name": "Bash", "input": {"command": f"echo {i}"}}]}})
        (folder / f"{sid}.jsonl").write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in lines), encoding="utf-8")

        # 1. Paginate with kinds=["assistant"] + budget 9000 -> every page <= 9000 UTF-8 bytes, visits all 6 without gaps or dupes!
        seen = []
        before = 0
        pages = 0
        while True:
            pages += 1
            self.assertLessEqual(pages, 10)
            replies, _ = run_mcp(
                RUNTIME_DIR / "server.py",
                ["--root", str(self.root), "--chat", "own", "--max-observation-bytes", "9000"],
                [{"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                  "params": {"name": "inspect_chat", "arguments": {"id": cid, "events": 40, "before": before, "kinds": ["assistant"], "query": "ответ"}}}],
            )
            raw_text = replies[1]["result"]["content"][0]["text"]
            self.assertLessEqual(len(raw_text.encode("utf-8")), 9000)
            payload = json.loads(raw_text)
            self.assertEqual(payload["raw_total"], 12)
            self.assertGreaterEqual(len(payload["transcript_events"]), 1)
            for ev in payload["transcript_events"]:
                self.assertEqual(ev["kind"], "assistant")
                seen.append(ev["text"].split(":")[0])
            if payload["next_before"] is None:
                break
            before = payload["next_before"]
        self.assertEqual(sorted(seen), [f"Ответ #{i}" for i in range(6)])
        self.assertEqual(len(seen), 6)

        # 2. Single item > 9000 UTF-8 bytes without explicit message_chars is shrunk (keeps >=1 event, <=9000 B, truncated=True).
        # Explicit message_chars raises ceiling so a long Cyrillic reply returns untruncated even with --max-observation-bytes 9000.
        big_text = "Длинный ответ: " + ("Ж" * 4000) + ("—" * 1200) + " КОНЕЦ"
        (folder / f"{sid}.jsonl").write_text(json.dumps({
            "type": "assistant", "timestamp": "2026-12-10T11:00:00Z",
            "message": {"content": [{"type": "text", "text": big_text}]}
        }, ensure_ascii=False), encoding="utf-8")
        replies_exp, _ = run_mcp(
            RUNTIME_DIR / "server.py",
            ["--root", str(self.root), "--chat", "own", "--max-observation-bytes", "9000"],
            [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": cid}}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": cid, "message_chars": 6000}}},
            ],
        )
        t_default = replies_exp[1]["result"]["content"][0]["text"]
        self.assertLessEqual(len(t_default.encode("utf-8")), 9000)
        d_default = json.loads(t_default)
        self.assertEqual(len(d_default["transcript_events"]), 1)
        self.assertTrue(d_default["transcript_events"][0]["truncated"])
        # Also verify top-level budget truncation when a single message itself exceeds 9000 UTF-8 bytes inside 4000 chars.
        huge_3byte = "—" * 3800  # 11,400 UTF-8 bytes, < 4000 chars!
        (folder / f"{sid}.jsonl").write_text(json.dumps({
            "type": "assistant", "timestamp": "2026-12-10T11:05:00Z",
            "message": {"content": [{"type": "text", "text": huge_3byte}]}
        }, ensure_ascii=False), encoding="utf-8")
        replies_3b, _ = run_mcp(
            RUNTIME_DIR / "server.py",
            ["--root", str(self.root), "--chat", "own", "--max-observation-bytes", "9000"],
            [{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": cid}}}],
        )
        t_3b = replies_3b[1]["result"]["content"][0]["text"]
        self.assertLessEqual(len(t_3b.encode("utf-8")), 9000)
        d_3b = json.loads(t_3b)
        self.assertTrue(d_3b["truncated"])
        self.assertEqual(len(d_3b["transcript_events"]), 1)
        self.assertTrue(d_3b["transcript_events"][0]["truncated"])

        t_explicit = replies_exp[2]["result"]["content"][0]["text"]
        ev_explicit = json.loads(t_explicit)["transcript_events"][0]
        self.assertEqual(ev_explicit["text"], big_text)
        self.assertNotIn("truncated", ev_explicit)

        # 3. Without --max-observation-bytes (Claude/Codex default), large multi-event Cyrillic output is NOT trimmed.
        (folder / f"{sid}.jsonl").write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in lines), encoding="utf-8")
        replies_unlimited, _ = run_mcp(
            RUNTIME_DIR / "server.py",
            ["--root", str(self.root), "--chat", "own"],
            [{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": cid, "events": 40}}}],
        )
        t_unlim = replies_unlimited[1]["result"]["content"][0]["text"]
        self.assertGreater(len(t_unlim.encode("utf-8")), 9000)
        self.assertEqual(len(json.loads(t_unlim)["transcript_events"]), 12)

    def test_all_chat_tools_honor_9000_byte_budget_and_read_messages_explicit_override(self):
        snap = self.root / "chat-directory.json"
        snap.write_text(json.dumps({
            "generatedAt": "2026-12-19T10:00:00Z",
            "chats": [
                {
                    "id": f"c{i}", "title": f"Чат #{i} " + ("ДлинноеНазвание" * 10),
                    "project": "switchboard", "agent": "Claude", "state": "unread",
                    "updated": f"2026-12-19T10:{i:02d}:00Z",
                    "messages": [{"role": "assistant", "text": f"Сообщение {j}: " + ("Текст кириллицей " * 80)} for j in range(8)],
                }
                for i in range(40)
            ],
        }, ensure_ascii=False), encoding="utf-8")
        idx = self.root / "chat-index.sqlite"
        chats = [
            (f"c{i}", "p1", "switchboard", "/p", f"Чат {i}", "Claude", 0, 1700000000.0 + i, "Сводка " * 100, 1700000000.0, 1700000000.0, 10, "Запрос " * 40)
            for i in range(30)
        ]
        messages = [
            ("c0", pos, "user" if pos % 2 == 0 else "assistant", 1700000000.0 + pos, f"Позиция {pos}: " + ("Кириллица " * 250))
            for pos in range(10)
        ]
        create_chat_index_db(idx, chats, messages)

        args = ["--snapshot", str(snap), "--index", str(idx), "--chat", "own", "--max-observation-bytes", "9000"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_chats", "arguments": {"filter": "all"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "read_chat", "arguments": {"chat_id": "c0", "last_n": 8}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"limit": 30}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "chat_outline", "arguments": {"chat_id": "c0"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "read_messages", "arguments": {"chat_id": "c0", "start": 0, "count": 10}}},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "read_messages", "arguments": {"chat_id": "c0", "start": 0, "count": 1, "max_chars": 6000}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        for req_id in (1, 2, 3, 4, 5):
            raw = replies[req_id]["result"]["content"][0]["text"]
            self.assertLessEqual(len(raw.encode("utf-8")), 9000, f"req {req_id} exceeded 9000 B")
            data = json.loads(raw)
            list_field = {1: "chats", 2: "messages", 3: "chats", 4: "user_messages", 5: "messages"}[req_id]
            self.assertGreaterEqual(len(data[list_field]), 1)
        # Paginating read_messages under 9000 B via next_start covers all 10 positions without gaps/dupes.
        seen_pos = []
        start = 0
        while start is not None:
            r_page, _ = run_mcp(
                RUNTIME_DIR / "server.py", args,
                [{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "read_messages", "arguments": {"chat_id": "c0", "start": start, "count": 10}}}],
            )
            txt = r_page[1]["result"]["content"][0]["text"]
            self.assertLessEqual(len(txt.encode("utf-8")), 9000)
            p = json.loads(txt)
            seen_pos.extend(m["position"] for m in p["messages"])
            start = p["next_start"]
        self.assertEqual(seen_pos, list(range(10)))
        # Explicit max_chars=6000 lifts the byte ceiling.
        r6 = json.loads(replies[6]["result"]["content"][0]["text"])
        self.assertEqual(len(r6["messages"]), 1)
        self.assertNotIn("truncated", r6["messages"][0])

        # Archived chat absent from snapshot falls back to chat-index.sqlite in read_chat.
        idx_arch = self.root / "arch-index.sqlite"
        create_chat_index_db(
            idx_arch,
            [("arch-1", "p1", "switchboard", "/p", "Archived Run", "Claude", 1, 1700000100.0, "summary", 1700000000.0, 1700000100.0, 2, "first")],
            [("arch-1", 0, "user", 1700000000.0, "hi"), ("arch-1", 1, "assistant", 1700000050.0, "final reply")],
        )
        arch_replies, _ = run_mcp(
            RUNTIME_DIR / "server.py",
            ["--snapshot", str(snap), "--index", str(idx_arch), "--chat", "own"],
            [{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "read_chat", "arguments": {"chat_id": "arch-1", "last_n": 1}}}],
        )
        self.assertFalse(arch_replies[1]["result"].get("isError"))
        arch_data = json.loads(arch_replies[1]["result"]["content"][0]["text"])
        self.assertEqual(arch_data["title"], "Archived Run")
        self.assertEqual(arch_data["state"], "archived")
        self.assertTrue(arch_data["archived"])
        self.assertEqual(arch_data["messages"], [{"role": "assistant", "text": "final reply"}])


def create_ledger_db(path: Path, decisions=None, daily=None, include_reason=True):
    conn = sqlite3.connect(str(path))
    if include_reason:
        conn.execute(
            """CREATE TABLE decisions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                date REAL NOT NULL,
                chat TEXT NOT NULL,
                run TEXT,
                project TEXT,
                role TEXT NOT NULL,
                agent TEXT NOT NULL,
                tool TEXT NOT NULL,
                capability TEXT NOT NULL,
                target TEXT NOT NULL,
                decision TEXT NOT NULL,
                turn TEXT,
                audit INTEGER NOT NULL,
                request_id TEXT,
                source TEXT,
                stage TEXT,
                outcome TEXT,
                rule_id TEXT,
                reason TEXT
            )"""
        )
    else:
        conn.execute(
            """CREATE TABLE decisions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                date REAL NOT NULL,
                chat TEXT NOT NULL,
                run TEXT,
                project TEXT,
                role TEXT NOT NULL,
                agent TEXT NOT NULL,
                tool TEXT NOT NULL,
                capability TEXT NOT NULL,
                target TEXT NOT NULL,
                decision TEXT NOT NULL,
                turn TEXT,
                audit INTEGER NOT NULL
            )"""
        )
    conn.execute(
        """CREATE TABLE daily (
            day TEXT NOT NULL,
            project TEXT,
            role TEXT NOT NULL,
            agent TEXT NOT NULL,
            capability TEXT NOT NULL,
            decision TEXT NOT NULL,
            count INTEGER NOT NULL
        )"""
    )
    for row in (decisions or []):
        if include_reason:
            conn.execute(
                """INSERT INTO decisions (
                    date, chat, run, project, role, agent, tool, capability, target,
                    decision, turn, audit, request_id, source, stage, outcome, rule_id, reason
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                row,
            )
        else:
            conn.execute(
                """INSERT INTO decisions (
                    date, chat, run, project, role, agent, tool, capability, target,
                    decision, turn, audit
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                row[:12],
            )
    for row in (daily or []):
        conn.execute(
            "INSERT INTO daily (day, project, role, agent, capability, decision, count) VALUES (?, ?, ?, ?, ?, ?, ?)",
            row,
        )
    conn.commit()
    conn.close()


class Phase3AppStateToolsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.proj_a = "11111111-1111-4111-8111-111111111111"
        self.proj_b = "22222222-2222-4222-8222-222222222222"
        self.chat_int = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        self.chat_sched = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
        self.chat_web = "web:cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        self.chat_mob = "mobile:dddddddd-dddd-4ddd-8ddd-dddddddddddd"
        self.job_id = "d5c13f9c-1234-4567-89ab-cdef01234567"
        self.run_id = "99999999-9999-4999-8999-999999999999"
        self.sess_int = "55555555-5555-4555-8555-555555555555"
        self.sess_sched = "66666666-6666-4666-8666-666666666666"

        self.now_ts = time.time()
        self.apple_now = self.now_ts - 978307200.0
        self.app_state = {
            "projects": [
                {
                    "id": self.proj_a,
                    "name": "vacancy-prepare",
                    "path": "/Users/test/vacancy-prepare",
                    "chatRoleID": "developer",
                    "jobRoleID": "developer",
                    "chatRoleAddOns": ["mail", "userChrome"],
                    "extraRoots": [{"path": "/Users/test/shared?token=sk-ant-api03-123456789012345678901234", "writable": False}],
                    "accessPresets": ["swift", "github"],
                    "commandSandbox": True,
                    "sandboxCommands": ["git status"],
                    "developmentEnvFiles": True,
                    "allowedDomains": ["api.example.com"],
                    "cookieSites": ["hh.ru"],
                    "mcpServers": {"github": {"approved": True}, "linear": {"approved": True}},
                    "chatModels": {"claude": {"model": "claude-sonnet-4-6", "effort": "high"}},
                    "keychainItems": [{"service": "vacancy-api", "account": "me"}],
                    "proxyCredentials": [{
                        "name": "corp-proxy",
                        "upstream": "https://alice:supersecretpassword@proxy.example.com:8443/v1",
                        "envVar": "HTTPS_PROXY",
                    }],
                    "grantOrigins": {
                        "preset:swift": {"addedAt": self.apple_now, "source": "proposal", "chatID": self.chat_int, "reason": "Build with sk-ant-api03-abcdef1234567890abcdef1234"},
                    },
                    "unknownSecretField": "MUST_NEVER_BE_RETURNED",
                },
                {
                    "id": self.proj_b,
                    "name": "hidden-proj",
                    "path": "/Users/test/hidden",
                    "hidden": True,
                    "chatRoleID": "editor",
                    "jobRoleID": "reader",
                },
                {
                    "id": "33333333-3333-4333-8333-333333333333",
                    "name": "deleted-proj",
                    "path": "/Users/test/deleted",
                    "removed": True,
                },
            ],
            "chats": [
                {
                    "id": self.chat_int,
                    "projectID": self.proj_a,
                    "title": "Interactive Dev Chat",
                    "inheritsProjectAccess": True,
                    "model": "claude-sonnet-4-6",
                    "effort": "high",
                    "nativeSession": {"connection": {"agent": "claude-code", "profile": "app"}, "nativeID": self.sess_int},
                },
                {
                    "id": self.chat_sched,
                    "projectID": self.proj_a,
                    "title": "Scheduled Run Chat",
                    "roleID": "routine-operator",
                    "inheritsProjectAccess": False,
                    "model": "claude-sonnet-4-6",
                    "nativeSession": {"connection": {"agent": "claude-code", "profile": "app"}, "nativeID": self.sess_sched},
                },
                {
                    "id": self.chat_web,
                    "projectID": self.proj_b,
                    "title": "Web Chat",
                    "inheritsProjectAccess": True,
                    "nativeSession": {"connection": {"agent": "codex", "profile": "original"}, "nativeID": "sess-web-1"},
                },
                {
                    "id": self.chat_mob,
                    "projectID": self.proj_a,
                    "title": "Mobile Chat",
                    "inheritsProjectAccess": True,
                    "nativeSession": {"connection": {"agent": "antigravity", "profile": "app"}, "nativeID": "sess-mob-1"},
                },
            ],
            "sharedRoots": [{"path": "/Users/test/common-root", "writable": False}],
            "roles": {"custom": [{"id": "custom-qa", "titleRU": "QA", "titleEN": "QA", "builtin": False}]},
            "mailAccount": {
                "email": "private@example.com",
                "imapHost": "imap.secret.internal",
                "password": "NEVER_EXPOSE_MAIL_SECRET",
            },
        }

        self.meta_db = self.root / "metadata.sqlite"
        create_metadata_db(self.meta_db, self.app_state, extra_rows={
            f"timing:{self.chat_int}": {
                "turn-int-1": {
                    "startedAt": self.apple_now - 120,
                    "completedAt": self.apple_now - 60,
                    "durationSeconds": 60,
                    "tokens": {"counts": {"input": 1000, "cached": 200, "output": 500}, "partial": False},
                },
            },
            f"usage:{self.chat_int}": {
                "last": 1500,
                "window": 200000,
                "input": 1000,
                "cached": 200,
                "output": 500,
                "measuredAt": self.apple_now - 60,
            },
            f"timing:{self.chat_sched}": {
                "turn-sched-1": {
                    "startedAt": self.apple_now - 90,
                    "completedAt": self.apple_now - 30,
                    "durationSeconds": 60,
                    "tokens": {"counts": {"input": 600, "cached": 100, "output": 300}, "partial": False},
                },
            },
            f"usage:{self.chat_sched}": {
                "last": 900,
                "window": 200000,
                "input": 600,
                "cached": 100,
                "output": 300,
                "measuredAt": self.apple_now - 30,
            },
        })

        self.jobs_file = self.root / "scheduled-jobs.json"
        self.jobs_file.write_text(json.dumps({
            "version": 1,
            "jobs": [
                {
                    "id": self.job_id,
                    "name": "vacancy-prepare Bearer secret_job_token_1234567890",
                    "projectID": self.proj_a,
                    "enabled": True,
                    "engine": "claude",
                    "model": "claude-sonnet-4-6",
                    "effort": "medium",
                    "roleID": "operator",  # exceeds project jobRoleID=developer -> must clamp to developer!
                    "schedule": {"rule": "0 9 * * *", "timeZone": "Europe/Warsaw"},
                    "nextRun": self.apple_now + 3600,
                    "browserSessionImport": {"profile": "Default", "site": "hh.ru"},
                    "precondition": {"command": "curl -H 'Authorization: Bearer topsecret1234567890' https://example.com"},
                    "routine": {"kind": "daily"},
                    "prompt": "Check vacancies with sk-ant-api03-123456789012345678901234 and ghp_123456789012345678901234567890123456",
                },
                {
                    "id": "e6d24f0a-1234-4567-89ab-cdef01234567",
                    "name": "nightly-codex-check",
                    "projectID": self.proj_b,
                    "enabled": False,
                    "engine": "codex",
                    "roleID": "developer",  # exceeds project B jobRoleID=reader -> clamps to reader!
                    "schedule": {"rule": "0 3 * * *", "timeZone": "UTC"},
                    "prompt": "Nightly codex summary",
                },
            ],
            "runs": [
                {
                    "id": self.run_id,
                    "jobID": self.job_id,
                    "name": "vacancy-prepare",
                    "projectID": self.proj_a,
                    "threadID": self.chat_sched,
                    "status": "completed",
                    "started": self.apple_now - 90,
                    "finished": self.apple_now - 30,
                    "output": "Fetched jobs; leaked token Bearer abcdef1234567890abcdef1234 should be redacted",
                },
            ],
        }, ensure_ascii=False), encoding="utf-8")

        self.index_db = self.root / "chat-index.sqlite"
        create_chat_index_db(
            self.index_db,
            chats=[
                (self.chat_int, self.proj_a, "vacancy-prepare", "/Users/test/vacancy-prepare", "Interactive Dev Chat", "Claude", 0, self.now_ts - 60, "Interactive summary", self.now_ts - 120, self.now_ts - 60, 2, "Check vacancies"),
                (self.chat_sched, self.proj_a, "vacancy-prepare", "/Users/test/vacancy-prepare", "Scheduled Run Chat", "Claude", 0, self.now_ts - 30, "Scheduled summary", self.now_ts - 90, self.now_ts - 30, 2, "Check vacancies"),
                (self.chat_web, self.proj_b, "hidden-proj", "/Users/test/hidden", "Web Chat", "Codex", 0, self.now_ts - 10, "Web summary", self.now_ts - 20, self.now_ts - 10, 2, "Check vacancies"),
            ],
            messages=[
                (self.chat_int, 0, "user", self.now_ts - 120, "Check vacancies please"),
                (self.chat_sched, 0, "user", self.now_ts - 90, "Check vacancies scheduled"),
                (self.chat_web, 0, "user", self.now_ts - 20, "Check vacancies web"),
            ],
        )

        self.ledger_db = self.root / "capability-ledger.sqlite"
        day_str = datetime.fromtimestamp(self.now_ts, timezone.utc).astimezone().strftime("%Y-%m-%d")
        create_ledger_db(
            self.ledger_db,
            decisions=[
                (self.now_ts - 50, self.chat_int, None, self.proj_a, "developer", "claude-code", "Bash", "shell", "curl -H 'Authorization: Bearer secret_cmd_1234567890'", "denied", "turn-int-1", 0, "req-1", "hook?token=ghp_123456789012345678901234567890123456", "pre", "blocked", "rule-Bearer secret_rule_12345678", "denyList Bearer secret_reason_12345678"),
                (self.now_ts - 40, self.chat_int, None, self.proj_a, "developer", "claude-code", "Read", "fileRead", "/Users/test/vacancy-prepare/README.md", "allowed", "turn-int-1", 0, "req-2", "boundary", "pre", "ok", None, "insideProject"),
                (self.now_ts - 30, self.chat_sched, self.run_id, self.proj_a, "routine-operator", "claude-code", "Bash", "shell", "ls ~/Documents", "denied", "turn-sched-1", 0, "req-3", "boundary", "pre", "blocked", None, "outsideBoundary"),
            ],
            daily=[
                (day_str, self.proj_a, "developer", "claude-code", "shell", "denied", 1),
                (day_str, self.proj_a, "developer", "claude-code", "fileRead", "allowed", 1),
            ],
        )

    def tearDown(self):
        self.tmp.cleanup()

    def test_app_state_gating_references_and_tools_list_ceiling(self):
        refs = self.root / "refs.json"
        refs.write_text(json.dumps({"chats": [self.chat_int]}), encoding="utf-8")
        base_args = ["--root", str(self.root), "--index", str(self.index_db), "--chat", "own"]

        # 1) Without --app-state: state tools & search_chats.scheduled hidden and rejected; inspect_chat not enriched.
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"scheduled": "scheduled"}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": self.chat_int}}},
        ]
        r_off, _ = run_mcp(RUNTIME_DIR / "server.py", base_args, reqs)
        tools_off = r_off[1]["result"]["tools"]
        names_off = [t["name"] for t in tools_off]
        for state_tool in ("list_scheduled_jobs", "get_scheduled_job", "get_project_settings", "usage_summary", "query_capability_ledger", "get_account_limits"):
            self.assertNotIn(state_tool, names_off)
        search_off = next(t for t in tools_off if t["name"] == "search_chats")
        self.assertNotIn("scheduled", search_off["inputSchema"]["properties"])
        self.assertTrue(r_off[2]["result"]["isError"])
        self.assertTrue(r_off[3]["result"]["isError"])
        insp_off = json.loads(r_off[4]["result"]["content"][0]["text"])
        for enriched_key in ("role", "add_ons", "model", "effort", "scheduled_job", "usage"):
            self.assertNotIn(enriched_key, insp_off)
        self.assertLessEqual(len(json.dumps(r_off[1]["result"], ensure_ascii=False).encode("utf-8")), 20000)

        # 2) With --app-state AND --references: STILL hidden and rejected!
        r_ref, _ = run_mcp(RUNTIME_DIR / "server.py", base_args + ["--app-state", "--references", str(refs)], reqs)
        names_ref = [t["name"] for t in r_ref[1]["result"]["tools"]]
        self.assertNotIn("list_scheduled_jobs", names_ref)
        self.assertTrue(r_ref[2]["result"]["isError"])
        self.assertTrue(r_ref[3]["result"]["isError"])
        insp_ref = json.loads(r_ref[4]["result"]["content"][0]["text"])
        self.assertNotIn("role", insp_ref)

        # 3) With --app-state (and no --references): all 6 tools + scheduled enum exposed, tools/list under ceiling.
        r_on, _ = run_mcp(RUNTIME_DIR / "server.py", base_args + ["--app-state"], [reqs[0], reqs[3]])
        tools_on = r_on[1]["result"]["tools"]
        names_on = [t["name"] for t in tools_on]
        for state_tool in ("list_scheduled_jobs", "get_scheduled_job", "get_project_settings", "usage_summary", "query_capability_ledger", "get_account_limits"):
            self.assertIn(state_tool, names_on)
        search_on = next(t for t in tools_on if t["name"] == "search_chats")
        self.assertEqual(search_on["inputSchema"]["properties"]["scheduled"]["enum"], ["all", "scheduled", "interactive"])
        self.assertLessEqual(len(json.dumps(r_on[1]["result"], ensure_ascii=False).encode("utf-8")), 30000)
        insp_on = json.loads(r_on[4]["result"]["content"][0]["text"])
        self.assertEqual(insp_on["role"]["id"], "developer")
        self.assertEqual(insp_on["add_ons"], ["mail", "userChrome"])
        self.assertEqual(insp_on["model"], "claude-sonnet-4-6")
        self.assertEqual(insp_on["effort"], "high")
        self.assertEqual(insp_on["usage"]["input"], 1000)
        self.assertEqual(insp_on["usage"]["output"], 500)
        self.assertEqual(insp_on["usage"]["uncached"], 800)

    def test_scheduled_jobs_redaction_role_clamp_and_prompt_override(self):
        args = ["--root", str(self.root), "--chat", "own", "--app-state", "--max-observation-bytes", "9000"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {"project": "vacancy-prepare", "enabled": True, "engine": "claude-code"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "get_scheduled_job", "arguments": {"id": self.job_id, "runs_limit": 5}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {"limit": 1, "offset": 0}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {"limit": 1, "offset": 1}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        listed = json.loads(replies[1]["result"]["content"][0]["text"])
        self.assertEqual(listed["status"], "ok")
        self.assertEqual(len(listed["jobs"]), 1)
        job_row = listed["jobs"][0]
        # Job requested operator but project jobRoleID=developer -> clamped to developer.
        self.assertEqual(job_row["role_id"], "developer")
        self.assertTrue(job_row["role_clamped"])
        self.assertEqual(job_row["browser_session_import"], {"profile": "Default", "site": "hh.ru"})
        self.assertEqual(job_row["job_id"], self.job_id)

        detail_raw = replies[2]["result"]["content"][0]["text"]
        self.assertLessEqual(len(detail_raw.encode("utf-8")), 9000)
        for leaked in ("secret_job_token_1234567890", "topsecret1234567890", "sk-ant-api03-", "ghp_1234567890", "abcdef1234567890abcdef1234"):
            self.assertNotIn(leaked, detail_raw)
        detail = json.loads(detail_raw)
        self.assertTrue(detail["untrusted_data"])
        self.assertEqual(detail["job"]["job_id"], self.job_id)
        self.assertEqual(detail["job"]["project_id"], self.proj_a)
        self.assertEqual(detail["runs"][0]["run_id"], self.run_id)
        self.assertEqual(detail["runs"][0]["chat_id"], self.chat_sched)
        # Pagination covers both jobs without gaps or duplicates.
        p0 = json.loads(replies[3]["result"]["content"][0]["text"])
        p1 = json.loads(replies[4]["result"]["content"][0]["text"])
        self.assertEqual(p0["next_offset"], 1)
        self.assertIsNone(p1["next_offset"])
        self.assertEqual(len({p0["jobs"][0]["job_id"], p1["jobs"][0]["job_id"]}), 2)

        # Explicit prompt_max_chars lifts the 9000 B observation ceiling.
        big_jobs = json.loads(self.jobs_file.read_text(encoding="utf-8"))
        big_jobs["jobs"][0]["prompt"] = "Промпт " * 1500  # ~10500 chars > 9000 UTF-8 bytes
        self.jobs_file.write_text(json.dumps(big_jobs, ensure_ascii=False), encoding="utf-8")
        r_big, _ = run_mcp(RUNTIME_DIR / "server.py", args, [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "get_scheduled_job", "arguments": {"id": self.job_id, "prompt_max_chars": 8000}}},
        ])
        d_big = json.loads(r_big[1]["result"]["content"][0]["text"])
        self.assertGreater(len(d_big["job"]["prompt"]), 7000)

    def test_project_settings_allowlist_redaction_and_mail_exclusion(self):
        args = ["--root", str(self.root), "--chat", "own", "--app-state"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "get_project_settings", "arguments": {"include_origins": True}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "get_project_settings", "arguments": {"include_hidden": False}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        raw = replies[1]["result"]["content"][0]["text"]
        for forbidden in ("mailAccount", "NEVER_EXPOSE_MAIL_SECRET", "imap.secret.internal", "MUST_NEVER_BE_RETURNED", "unknownSecretField", "supersecretpassword", "sk-ant-api03-"):
            self.assertNotIn(forbidden, raw)
        data = json.loads(raw)
        self.assertEqual(data["status"], "ok")
        self.assertEqual(len(data["projects"]), 2)  # removed project excluded
        self.assertEqual(data["shared_roots"], [{"path": "/Users/test/common-root", "writable": False}])
        proj_a = next(p for p in data["projects"] if p["project_id"] == self.proj_a)
        self.assertEqual(proj_a["keychain_items"], [{"service": "vacancy-api", "account": "me"}])
        self.assertEqual(proj_a["proxy_credentials"], [{
            "name": "corp-proxy",
            "upstream": "https://proxy.example.com:8443/v1",
            "env_var": "HTTPS_PROXY",
        }])
        self.assertEqual(proj_a["approved_mcp_servers"], ["github", "linear"])
        self.assertIn("preset:swift", proj_a["grant_origins"])
        self.assertEqual(proj_a["grant_origins"]["preset:swift"]["chat_id"], self.chat_int)

        # include_hidden=False drops hidden-proj.
        data_vis = json.loads(replies[2]["result"]["content"][0]["text"])
        self.assertEqual([p["name"] for p in data_vis["projects"]], ["vacancy-prepare"])

    def rebuild_metadata(self, extra_rows=None):
        for path in (self.meta_db, Path(str(self.meta_db) + "-wal"), Path(str(self.meta_db) + "-shm")):
            path.unlink(missing_ok=True)
        create_metadata_db(self.meta_db, self.app_state, extra_rows=extra_rows or {})

    def call_tool(self, name, *variants):
        reqs = [{"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
                for i, arguments in enumerate(variants)]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(self.root), "--chat", "own", "--app-state"], reqs)
        return [json.loads(replies[i]["result"]["content"][0]["text"]) for i in range(len(variants))]

    def test_project_settings_resolve_the_coding_worker_like_the_app(self):
        # `CodingWorkerTests.swift` resolves the same cases with `CodingWorkerSettings` and `CodingWorkerOverride`.
        cases = json.loads((ROOT / "Tests/Fixtures/coding-worker-settings-parity.json").read_text(encoding="utf-8"))["cases"]
        module = load_module("_test_projects_parity", RUNTIME_DIR / "projects.py")
        names = {"maxTurns": "max_turns", "timeoutSeconds": "timeout_seconds"}
        self.assertGreater(len(cases), 10)
        for case in cases:
            resolved = module._project_coding_worker(case["override"], module._coding_worker_settings(case["global"]))
            self.assertEqual(resolved, {names.get(key, key): value for key, value in case["expected"].items()}, case["name"])
        # Broken stored values never reach the caller.
        self.assertEqual(module._coding_worker_settings({"enabled": 1, "model": 5, "effort": None, "maxTurns": True, "timeoutSeconds": "9"}),
                         module.CODING_WORKER_DEFAULTS)

        self.app_state["codingWorker"] = {"enabled": True, "model": "claude-opus-5-6", "effort": "low", "maxTurns": 99, "timeoutSeconds": 5,
                                          "unknownSecretField": "MUST_NEVER_BE_RETURNED"}
        self.app_state["projects"][0]["codingWorker"] = {"effort": "high", "unknownSecretField": "MUST_NEVER_BE_RETURNED"}
        self.rebuild_metadata()
        settings, = self.call_tool("get_project_settings", {})
        base = {"enabled": True, "model": "claude-opus-5-6", "effort": "low", "max_turns": 60, "timeout_seconds": 60}
        self.assertEqual(settings["coding_worker"], base)
        self.assertEqual({project["project_id"]: project["coding_worker"] for project in settings["projects"]},
                         {self.proj_a: {**base, "effort": "high"}, self.proj_b: base})

    def test_project_settings_app_view_and_new_project_fields(self):
        default, without = self.call_tool("get_project_settings", {}, {"include_app": False})
        self.assertNotIn("app", without)
        self.assertEqual(default["app"], {
            "coding_worker": default["coding_worker"], "visual_task_routing": {"enabled": True, "model": "claude-opus-5-6"},
            "turn_progress_auto_summary": None, "semantic_memory": False, "autonomy": {"enabled": False, "self_healing": "off", "assistant_mode": "off"},
            "shared_roots": default["shared_roots"], "backlog_hub": None, "auto_archive": {"enabled": True, "timeout_minutes": 20}})
        hidden = next(p for p in default["projects"] if p["project_id"] == self.proj_b)
        self.assertEqual({key: hidden[key] for key in ("memory_scope", "ssh_targets", "autonomy_mode", "delivery_boundary", "assistant_enabled", "allow_offline_backlog_worker",
                                                       "autonomy_verify_command", "autonomy_prepare_command", "autonomy_hotspots", "autonomy_protected_paths", "mcp_servers")},
                         {"memory_scope": "isolated", "ssh_targets": [], "autonomy_mode": "off", "delivery_boundary": "own", "assistant_enabled": False,
                          "allow_offline_backlog_worker": False, "autonomy_verify_command": None, "autonomy_prepare_command": None,
                          "autonomy_hotspots": [], "autonomy_protected_paths": [], "mcp_servers": {"approved": [], "available": []}})

        folder = self.root / "project"
        folder.mkdir()
        mcp = folder / ".mcp.json"
        servers = {"linear": {"url": "https://MUST_NEVER_BE_RETURNED"}, "db": {"command": "run", "env": {"KEY": "MUST_NEVER_BE_RETURNED"}},
                   "switchboard_chats": {"command": "x"}, "claude_ai_mail": {"command": "x"}, "bad name": {"command": "x"}, "empty": {}}
        mcp.write_text(json.dumps({"mcpServers": servers}), encoding="utf-8")
        secret = "MUST_NEVER_BE_RETURNED"
        self.app_state.update(
            visualTaskRouting={"enabled": False, "model": " ", "x": secret}, semanticMemoryEnabled=True, coordinatorAutonomyEnabled=True,
            autonomySelfHealingMode="shadow", assistantMode="shadow", assistantEnabledProjects=[self.proj_a.lower()],
            autoArchiveInactiveChats=False, autoArchiveTimeoutHours=4, sqliteBackup={"key": secret},
            backlogHub={"hubPath": "/hub", "backlogFile": "wiki/backlog.md", "inboxFolder": "inbox", "x": secret}, turnProgressAutoSummary=True)
        self.app_state["projects"][0].update(
            path=str(folder), memoryScope={"kind": "shared", "slug": "work"}, autonomyMode="branchOnly", deliveryBoundary="client",
            allowOfflineBacklogWorker=True, autonomyVerifyCommand="make test",
            autonomyVerifyPrepareCommand="make deps", autonomyHotspots=["a.swift"], autonomyProtectedPaths=["b/**"],
            sshTargets=[{"host": "h", "user": "u", "keyName": secret, "port": 2222}, {"host": "h2", "user": "u", "keyName": secret}])
        self.rebuild_metadata()
        settings, = self.call_tool("get_project_settings", {"project": self.proj_a})
        self.assertNotIn(secret, json.dumps(settings))
        app, project = settings["app"], settings["projects"][0]
        self.assertEqual(app["visual_task_routing"], {"enabled": False, "model": "claude-opus-5-6"})
        self.assertEqual((app["semantic_memory"], app["turn_progress_auto_summary"]), (True, True))
        self.assertEqual(app["autonomy"], {"enabled": True, "self_healing": "shadow", "assistant_mode": "shadow"})
        self.assertEqual(app["backlog_hub"], {"hub_path": "/hub", "backlog_file": "wiki/backlog.md", "inbox_folder": "inbox"})
        self.assertEqual(app["auto_archive"], {"enabled": False, "timeout_minutes": 240})
        self.assertEqual(project["memory_scope"], "shared:work")
        self.assertEqual(project["ssh_targets"], [{"host": "h", "user": "u", "port": 2222}, {"host": "h2", "user": "u"}])
        self.assertEqual((project["autonomy_mode"], project["delivery_boundary"], project["assistant_enabled"], project["allow_offline_backlog_worker"]),
                         ("branchOnly", "client", True, True))
        self.assertEqual((project["autonomy_verify_command"], project["autonomy_prepare_command"]), ("make test", "make deps"))
        self.assertEqual((project["autonomy_hotspots"], project["autonomy_protected_paths"]), (["a.swift"], ["b/**"]))
        self.assertEqual(project["mcp_servers"], {"approved": ["github", "linear"], "available": ["db", "linear"]})

        module = load_module("_test_projects_mcp", RUNTIME_DIR / "projects.py")
        text = mcp.read_text(encoding="utf-8")
        for broken in (text + " " * module.MCP_FILE_LIMIT, "{", "[]", '{"mcpServers": []}'):
            mcp.write_text(broken, encoding="utf-8")
            self.assertEqual(module._available_mcp_servers(str(folder)), [])
        (folder / "real.json").write_text(text, encoding="utf-8")
        mcp.unlink()
        mcp.symlink_to(folder / "real.json")
        self.assertEqual(module._available_mcp_servers(str(folder)), [])
        self.app_state["autoArchiveTimeoutMinutes"] = 60
        self.assertEqual(module._auto_archive_view(self.app_state)["timeout_minutes"], 60)

    def test_project_settings_app_is_null_without_the_store(self):
        empty = self.root / "empty"
        empty.mkdir()
        calls = [{"jsonrpc": "2.0", "id": index, "method": "tools/call", "params": {"name": "get_project_settings", "arguments": arguments}}
                 for index, arguments in enumerate(({}, {"include_app": False}, {"include_app": 1}))]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(empty), "--chat", "own", "--app-state"], calls)
        first, second = (json.loads(replies[index]["result"]["content"][0]["text"]) for index in range(2))
        self.assertEqual((first["status"], first["app"]), ("missing", None))
        self.assertNotIn("app", second)
        self.assertTrue(replies[2]["result"]["isError"])

    def test_usage_summary_counts_worker_outcomes_and_refused_calls(self):
        def worker(name, **extra):
            end = self.apple_now - 50
            return {"id": name, "status": "completed", "currentTurn": 4, "startedAt": end - 100, "updatedAt": end, "finishedAt": end, **extra}

        chats = {chat["id"]: chat for chat in self.app_state["chats"]}
        chats[self.chat_mob].update(codingWorker=worker(
            "cw-1", verificationStatus="passed", hitTurnCap=False, workerChangedCount=3, unattributedChangedCount=1, preexistingDirtyCount=2,
        ), codingWorkerHistory=[
            worker("cw-2", verificationStatus="passed", hitTurnCap=True, workerChangedCount=4),
            worker("cw-3", verificationStatus="in_flight", status="timed_out", preexistingDirtyCount=5),
            worker("cw-4", verificationStatus="future", status="max_turns", hitTurnCap=True),
            worker("cw-legacy", status="max_turns", workerChangedCount="7"),
        ])
        chats[self.chat_web]["codingWorker"] = worker("cw-web")
        self.rebuild_metadata()

        def row(chat, reason, age=60):
            return json.dumps({"chat_id": chat, "reason": reason, "timestamp": datetime.fromtimestamp(self.now_ts - age, timezone.utc).isoformat()})

        def log(folder, *lines):
            path = self.root / "coding-workers" / folder / "rejections.jsonl"
            path.parent.mkdir(parents=True)
            path.write_text("\n".join(lines) + "\n", encoding="utf-8")
            return path

        log("mobile_a", row(self.chat_mob, "effort_invalid"), row(self.chat_mob, "effort_invalid"), row(self.chat_mob, "goal_invalid", 40 * 86400),
            row(self.chat_mob, "Free text"), "{broken", "[]", json.dumps({"chat_id": self.chat_mob, "reason": "goal_invalid"}))
        log("int", row(self.chat_int, "spec_too_long"))
        stale = log("stale", row(self.chat_sched, "goal_invalid"))
        os.utime(stale, (self.now_ts - 40 * 86400,) * 2)
        # Neither a linked file nor a linked folder may lead out of `coding-workers`.
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "rejections.jsonl").write_text(row(self.chat_int, "outside") + "\n", encoding="utf-8")
        os.symlink(outside, self.root / "coding-workers/linked")
        (self.root / "coding-workers/link").mkdir()
        os.symlink(outside / "rejections.jsonl", self.root / "coding-workers/link/rejections.jsonl")
        os.mkfifo(self.root / "coding-workers/int/other")
        (self.root / "coding-workers/pipe").mkdir()
        os.mkfifo(self.root / "coding-workers/pipe/rejections.jsonl")

        since = {"since": datetime.fromtimestamp(self.now_ts - 86400, timezone.utc).isoformat()}
        plain, chat, project, codex, unbounded = (reply["coding_workers"] for reply in self.call_tool(
            "usage_summary", since, {**since, "chat_id": self.chat_mob}, {**since, "project": "hidden-proj"}, {**since, "agent": "codex"}, {}))
        self.assertEqual(plain["verification_status_counts"], {"passed": 2, "in_flight": 1, "not_run": 1})
        self.assertEqual((plain["capped_runs"], plain["timed_out_runs"]), (3, 1))
        self.assertEqual(plain["attribution_totals"], {"worker_changed": 7, "unattributed_changed": 1, "preexisting_dirty": 7})
        self.assertEqual(plain["schema_rejections_by_reason"], {"effort_invalid": 2, "spec_too_long": 1})
        # Attempts: the mobile chat (runs and refusals), the web chat (a run) and the interactive chat (a refusal).
        self.assertEqual((plain["chats_with_rejection"], plain["chats_with_attempts"]), (2, 3))
        self.assertNotIn("rejections_truncated", plain)
        self.assertEqual((chat["schema_rejections_by_reason"], chat["chats_with_rejection"], chat["chats_with_attempts"]), ({"effort_invalid": 2}, 1, 1))
        self.assertEqual((project["schema_rejections_by_reason"], project["chats_with_attempts"], project["verification_status_counts"]), ({}, 1, {}))
        self.assertEqual((codex["schema_rejections_by_reason"], codex["chats_with_attempts"]), ({}, 0))
        self.assertEqual(unbounded["schema_rejections_by_reason"], {"effort_invalid": 2, "goal_invalid": 2, "spec_too_long": 1})

        # A cap keeps the newest lines and files, and says so.
        usage = load_module("_test_usage_rejections", RUNTIME_DIR / "usage.py")
        usage.MAX_REJECTION_FILES = 1
        os.utime(self.root / "coding-workers/int/rejections.jsonl", (self.now_ts + 60,) * 2)
        usage.MAX_REJECTION_FILE_BYTES = len(row(self.chat_int, "spec_too_long")) + 1
        found = usage._coding_worker_rejections(self.root, {}, None, None, None, None)
        self.assertEqual(found, ([(self.chat_int, "spec_too_long")], True))

    def test_usage_summary_metadata_and_claude_subagents_dedup_and_symlink_safety(self):
        # Create Claude subagent transcripts (nested + legacy + main + symlink escape).
        slug_dir = self.root / "claude" / "projects" / "slug-vac"
        sub_dir = slug_dir / self.sess_int / "subagents"
        sub_dir.mkdir(parents=True)
        iso_now = datetime.fromtimestamp(self.now_ts - 30, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        # Main session file MUST be ignored (otherwise double-counted!).
        (slug_dir / f"{self.sess_int}.jsonl").write_text(json.dumps({
            "type": "assistant", "timestamp": iso_now, "sessionId": self.sess_int, "requestId": "main-req",
            "message": {"id": "main-msg", "model": "claude-sonnet-4-6", "usage": {"input_tokens": 99999, "output_tokens": 99999}},
        }) + "\n", encoding="utf-8")
        # Nested subagent file with duplicated streamed (message.id, requestId) and omitted isSidechain (#35800).
        (sub_dir / "agent-sub1.jsonl").write_text("\n".join([
            json.dumps({
                "type": "assistant", "timestamp": iso_now, "sessionId": self.sess_int, "agentId": "sub1", "requestId": "r1",
                "message": {"id": "m1", "model": "claude-haiku-4-5", "usage": {"input_tokens": 100, "cache_creation_input_tokens": 50, "cache_read_input_tokens": 200, "output_tokens": 40}},
            }),
            json.dumps({
                "type": "assistant", "timestamp": iso_now, "sessionId": self.sess_int, "agentId": "sub1", "requestId": "r1",
                "message": {"id": "m1", "model": "claude-haiku-4-5", "usage": {"input_tokens": 100, "cache_creation_input_tokens": 50, "cache_read_input_tokens": 200, "output_tokens": 120}},
            }),
        ]) + "\n", encoding="utf-8")
        # Legacy flat subagent file.
        (slug_dir / "agent-legacy1.jsonl").write_text(json.dumps({
            "type": "assistant", "timestamp": iso_now, "sessionId": self.sess_int, "agentId": "legacy1", "requestId": "r2",
            "message": {"id": "m2", "model": "claude-haiku-4-5", "usage": {"input_tokens": 300, "output_tokens": 50}},
        }) + "\n", encoding="utf-8")
        # Symlink escaping outside claude/projects/ MUST be skipped!
        outside = self.root / "outside-secret.jsonl"
        outside.write_text(json.dumps({
            "type": "assistant", "timestamp": iso_now, "sessionId": self.sess_int, "agentId": "evil", "requestId": "r3",
            "message": {"id": "m3", "model": "claude-haiku-4-5", "usage": {"input_tokens": 777777, "output_tokens": 1}},
        }) + "\n", encoding="utf-8")
        os.symlink(str(outside), str(sub_dir / "agent-evil.jsonl"))

        today = datetime.fromtimestamp(self.now_ts, timezone.utc).astimezone().strftime("%Y-%m-%d")
        # Just after midnight the oldest fixture (now - 120 s) belongs to the previous day.
        first_day = datetime.fromtimestamp(self.now_ts - 120, timezone.utc).astimezone().strftime("%Y-%m-%d")
        args = ["--root", str(self.root), "--chat", "own", "--app-state"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "usage_summary", "arguments": {"since": first_day, "until": today, "group_by": "chat", "include_claude_subagents": True}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "usage_summary", "arguments": {"since": "2026-01-01", "until": "2026-01-20", "include_claude_subagents": True}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "usage_summary", "arguments": {"since": first_day, "until": today, "group_by": "project"}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "usage_summary", "arguments": {"since": first_day, "until": today, "group_by": "chat", "include_claude_subagents": True, "offset": 1}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        u = json.loads(replies[1]["result"]["content"][0]["text"])
        self.assertEqual(u["status"], "ok")
        sub = u["claude_subagents"]
        self.assertTrue(sub["included"])
        self.assertEqual(sub["files_scanned"], 2)  # sub1 + legacy1; main & evil symlink excluded
        self.assertEqual(sub["calls"], 2)          # deduplicated (m1, r1) + (m2, r2)
        # sub1: input=100+50+200=350, output=120 (max of 40 and 120); legacy1: input=300, output=50 -> total=820
        self.assertEqual(sub["output_tokens"], 170)
        self.assertEqual(sub["total_tokens"], 820)
        # Later pages keep the totals without repeating the top list.
        self.assertEqual(len(sub["top_subagents"]), 2)
        paged = json.loads(replies[4]["result"]["content"][0]["text"])["claude_subagents"]
        self.assertEqual(paged, {key: value for key, value in sub.items() if key != "top_subagents"})
        # Window > 7 days without chat_id rejected.
        self.assertTrue(replies[2]["result"]["isError"])
        # group_by=project works cleanly.
        u_proj = json.loads(replies[3]["result"]["content"][0]["text"])
        self.assertEqual(u_proj["groups"][0]["project"], "vacancy-prepare")
        self.assertEqual(u_proj["totals"]["turns"], 2)

    def test_usage_summary_counts_coding_workers(self):
        def worker(name, age, tokens=None, **extra):
            end = self.apple_now - age
            value = {"id": name, "goal": "Goal " + "g" * 200, "model": "claude-opus-5-6", "status": "completed", "currentTurn": 4,
                     "startedAt": end - 100, "updatedAt": end, "finishedAt": end, **extra}
            if tokens:
                value["tokens"] = dict(zip(("input", "cached", "output"), tokens))
            return value

        chats = {chat["id"]: chat for chat in self.app_state["chats"]}
        current = worker("cw-1", 50, (5000, 4000, 100))
        # The history repeats the current run, holds a run of an older build and one outside the window.
        chats[self.chat_mob].update(codingWorker=current, codingWorkerHistory=[
            current, worker("cw-legacy", 55), worker("cw-old", 40 * 86400, (70000, 0, 7))])
        chats[self.chat_web]["codingWorker"] = worker("cw-web", 45, (300, 0, 20))
        self.rebuild_metadata(extra_rows={
            f"timing:{self.chat_mob}": {"t": {"startedAt": self.apple_now - 70, "completedAt": self.apple_now - 60, "durationSeconds": 10,
                                              "tokens": {"counts": {"input": 10, "cached": 0, "output": 5}}}}})
        since = datetime.fromtimestamp(self.now_ts - 86400, timezone.utc).isoformat()
        variants = [
            {}, {"include_coding_workers": False}, {"group_by": "agent"}, {"agent": "codex"}, {"agent": "claude-code"},
            {"project": "hidden-proj"}, {"chat_id": self.chat_mob}, {"offset": 1}, {"since": None}, {"include_coding_workers": 1},
        ]
        reqs = [{"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": "usage_summary", "arguments": {
                    key: value for key, value in {"since": since, **variant}.items() if value is not None}}}
                for i, variant in enumerate(variants, 1)]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(self.root), "--chat", "own", "--app-state"], reqs)
        self.assertTrue(replies[len(variants)]["result"]["isError"])
        plain, without, by_agent, codex, claude, project, chat, paged, unbounded = (
            json.loads(replies[i]["result"]["content"][0]["text"]) for i in range(1, len(variants)))

        runs = plain["coding_workers"]
        self.assertEqual({key: value for key, value in runs.items() if key != "top_runs"}, {
            "included": True, "runs": 3, "runs_without_tokens": 1, "turns": 12, "duration_seconds": 300, "input_tokens": 5300,
            "cached_tokens": 4000, "uncached_tokens": 1300, "output_tokens": 120, "total_tokens": 5420,
            "verification_status_counts": {}, "capped_runs": 0, "timed_out_runs": 0,
            "attribution_totals": {"worker_changed": 0, "unattributed_changed": 0, "preexisting_dirty": 0},
            "schema_rejections_by_reason": {}, "chats_with_rejection": 0, "chats_with_attempts": 2})
        self.assertEqual([run["worker_id"] for run in runs["top_runs"]], ["cw-1", "cw-web", "cw-legacy"])
        self.assertIsNone(runs["top_runs"][2]["total_tokens"])
        self.assertEqual(plain["totals"], {"turns": 1, "duration_seconds": 10, "input_tokens": 5310, "cached_tokens": 4000,
                                           "uncached_tokens": 1310, "output_tokens": 125, "total_tokens": 5435})
        mobile = plain["groups"][0]
        self.assertEqual((mobile["chat_id"], mobile["agent"], mobile["total_tokens"], mobile["coding_worker_runs"], mobile["coding_worker_tokens"]),
                         (self.chat_mob, "antigravity", 5115, 2, 5100))

        self.assertNotIn("coding_workers", without)
        self.assertEqual(without["totals"]["total_tokens"], 15)
        self.assertNotIn("coding_worker_runs", without["groups"][0])

        agents = {group["agent"]: group for group in by_agent["groups"]}
        self.assertEqual(set(agents), {"claude-code", "antigravity"})
        self.assertEqual((agents["claude-code"]["total_tokens"], agents["antigravity"]["total_tokens"]), (5420, 15))
        self.assertTrue(by_agent["tokens_available_by_agent"]["claude-code"])

        self.assertEqual((codex["coding_workers"]["runs"], codex["totals"]["total_tokens"]), (0, 0))
        self.assertEqual((claude["coding_workers"]["runs"], claude["totals"]["total_tokens"]), (3, 5420))
        self.assertEqual([run["worker_id"] for run in project["coding_workers"]["top_runs"]], ["cw-web"])
        self.assertEqual((chat["coding_workers"]["runs"], chat["totals"]["total_tokens"]), (2, 5115))
        self.assertEqual(paged["coding_workers"]["runs"], 3)
        self.assertNotIn("top_runs", paged["coding_workers"])
        self.assertEqual(unbounded["coding_workers"]["runs"], 4)

    def test_capability_ledger_modes_redaction_and_older_schema(self):
        args = ["--root", str(self.root), "--chat", "own", "--app-state"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events", "only_non_allowed": True}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "summary", "only_non_allowed": True}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "daily", "only_non_allowed": True}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "daily", "reason": "denyList"}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        ev_raw = replies[1]["result"]["content"][0]["text"]
        for secret in ("secret_cmd_1234567890", "ghp_1234567890", "secret_rule_12345678", "secret_reason_12345678"):
            self.assertNotIn(secret, ev_raw)
        ev = json.loads(ev_raw)
        self.assertEqual(ev["total_events"], 2)
        self.assertTrue(all(e["decision"] != "allowed" for e in ev["events"]))
        self.assertEqual(ev["events"][0]["chat_id"], self.chat_sched)
        self.assertEqual(ev["events"][1]["chat_id"], self.chat_int)

        summ_raw = replies[2]["result"]["content"][0]["text"]
        self.assertNotIn("secret_cmd_1234567890", summ_raw)
        summ = json.loads(summ_raw)
        self.assertEqual(summ["total_decisions"], 2)

        daily = json.loads(replies[3]["result"]["content"][0]["text"])
        self.assertEqual(daily["total_rows"], 1)
        self.assertEqual(daily["rows"][0]["decision"], "denied")

        # daily rejects reason/chat_id/tool.
        self.assertTrue(replies[4]["result"]["isError"])

        # Older ledger schema without 'reason' column: filtering by reason -> unsupported_schema_column; without reason -> ok!
        old_root = self.root / "old-ledger-root"
        old_root.mkdir()
        create_ledger_db(
            old_root / "capability-ledger.sqlite",
            decisions=[(self.now_ts - 10, self.chat_int, None, self.proj_a, "developer", "claude-code", "Bash", "shell", "echo ok", "denied", "t1", 0)],
            include_reason=False,
        )
        r_old, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(old_root), "--chat", "own", "--app-state"], [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events", "reason": "denyList"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events"}}},
        ])
        self.assertTrue(r_old[1]["result"]["isError"])
        self.assertIn("unsupported_schema_column", r_old[1]["result"]["content"][0]["text"])
        self.assertFalse(r_old[2]["result"].get("isError", False))

    def test_search_chats_scheduled_sql_filter_and_protected_ids(self):
        args = ["--root", str(self.root), "--index", str(self.index_db), "--chat", "own", "--app-state"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"query": "vacancies", "scheduled": "scheduled", "limit": 1}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"query": "vacancies", "scheduled": "interactive", "limit": 1, "offset": 0}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "search_chats", "arguments": {"query": "vacancies", "scheduled": "interactive", "limit": 1, "offset": 1}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": self.chat_sched}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": self.chat_web}}},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": f"switchboard-chat:{self.chat_mob}"}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        s_sched = json.loads(replies[1]["result"]["content"][0]["text"])
        self.assertEqual(s_sched["matched_chats"], 1)
        self.assertEqual([c["chat_id"] for c in s_sched["chats"]], [self.chat_sched])
        self.assertIn("classification_note", s_sched)

        s_int_0 = json.loads(replies[2]["result"]["content"][0]["text"])
        s_int_1 = json.loads(replies[3]["result"]["content"][0]["text"])
        self.assertEqual(s_int_0["matched_chats"], 2)
        self.assertEqual(s_int_0["next_offset"], 1)
        self.assertIsNone(s_int_1["next_offset"])
        self.assertEqual({s_int_0["chats"][0]["chat_id"], s_int_1["chats"][0]["chat_id"]}, {self.chat_int, self.chat_web})

        insp_sched = json.loads(replies[4]["result"]["content"][0]["text"])
        self.assertEqual(insp_sched["scheduled_job"]["job_id"], self.job_id)
        self.assertEqual(insp_sched["scheduled_job"]["run_id"], self.run_id)
        self.assertEqual(insp_sched["role"]["id"], "routine-operator")
        # Protected ID chains (web:, mobile:, switchboard-chat:) remain intact.
        insp_web = json.loads(replies[5]["result"]["content"][0]["text"])
        self.assertEqual(insp_web["chat_id"], self.chat_web)
        insp_mob = json.loads(replies[6]["result"]["content"][0]["text"])
        self.assertEqual(insp_mob["chat_id"], self.chat_mob)

    def test_store_error_classification_and_missing_vs_errors(self):
        # 1) Missing scheduled-jobs.json and capability-ledger.sqlite -> valid status="missing" (not error).
        empty_root = self.root / "empty-root"
        empty_root.mkdir()
        r_miss, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(empty_root), "--chat", "own", "--app-state"], [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events"}}},
        ])
        self.assertFalse(r_miss[1]["result"].get("isError", False))
        self.assertEqual(json.loads(r_miss[1]["result"]["content"][0]["text"])["status"], "missing")
        self.assertFalse(r_miss[2]["result"].get("isError", False))
        self.assertEqual(json.loads(r_miss[2]["result"]["content"][0]["text"])["status"], "missing")

        # 2) unsupported_version on scheduled-jobs.json.
        ver_root = self.root / "ver-root"
        ver_root.mkdir()
        (ver_root / "scheduled-jobs.json").write_text(json.dumps({"version": 99, "jobs": [], "runs": []}), encoding="utf-8")
        r_ver, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(ver_root), "--chat", "own", "--app-state"], [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {}}},
        ])
        self.assertTrue(r_ver[1]["result"]["isError"])
        self.assertIn("unsupported_version", r_ver[1]["result"]["content"][0]["text"])

        # 3) corrupt JSON and corrupt sqlite.
        corrupt_root = self.root / "corrupt-root"
        corrupt_root.mkdir()
        (corrupt_root / "scheduled-jobs.json").write_text("{not json", encoding="utf-8")
        (corrupt_root / "capability-ledger.sqlite").write_bytes(b"not a sqlite file at all")
        r_cor, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(corrupt_root), "--chat", "own", "--app-state"], [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events"}}},
        ])
        self.assertIn("corrupt", r_cor[1]["result"]["content"][0]["text"])
        self.assertIn("corrupt", r_cor[2]["result"]["content"][0]["text"])

        # 4) permission_denied on scheduled-jobs.json (skip if running as root).
        if os.geteuid() != 0:
            perm_root = self.root / "perm-root"
            perm_root.mkdir()
            pfile = perm_root / "scheduled-jobs.json"
            pfile.write_text(json.dumps({"version": 1, "jobs": [], "runs": []}), encoding="utf-8")
            os.chmod(pfile, 0o000)
            try:
                r_perm, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(perm_root), "--chat", "own", "--app-state"], [
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {}}},
                ])
                self.assertTrue(r_perm[1]["result"]["isError"])
                self.assertIn("permission_denied", r_perm[1]["result"]["content"][0]["text"])
            finally:
                os.chmod(pfile, 0o600)

        # 5) busy on locked capability-ledger.sqlite.
        lock_conn = sqlite3.connect(str(self.ledger_db), isolation_level=None)
        lock_conn.execute("BEGIN EXCLUSIVE")
        try:
            r_busy, _ = run_mcp(RUNTIME_DIR / "server.py", ["--root", str(self.root), "--chat", "own", "--app-state"], [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events"}}},
            ])
            self.assertTrue(r_busy[1]["result"]["isError"])
            self.assertIn("busy", r_busy[1]["result"]["content"][0]["text"])
        finally:
            lock_conn.execute("ROLLBACK")
            lock_conn.close()

    def test_broken_jobs_module_fails_soft_and_no_pycache_without_B(self):
        rt = self.root / "rt-failsoft"
        rt.mkdir()
        for src in RUNTIME_DIR.glob("*.py"):
            shutil.copy2(src, rt / src.name)
        (rt / "jobs.py").write_text("def broken(:\n", encoding="utf-8")
        # Run WITHOUT -B to also verify sys.dont_write_bytecode = True across all loaded modules!
        env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
        proc = subprocess.Popen(
            ["/usr/bin/python3", str(rt / "server.py"), "--root", str(self.root), "--chat", "own", "--app-state"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
        )
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "get_project_settings", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "usage_summary", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "inspect_chat", "arguments": {"id": self.chat_int}}},
        ]
        stdout, _ = proc.communicate("\n".join(json.dumps(r) for r in reqs) + "\n", timeout=15)
        self.assertEqual(proc.returncode, 0)
        replies = {json.loads(line)["id"]: json.loads(line) for line in stdout.splitlines() if line.strip()}
        self.assertTrue(replies[1]["result"]["isError"])
        for ok_id in (2, 3, 4, 5):
            self.assertFalse(replies[ok_id]["result"].get("isError", False), f"req {ok_id} should succeed")
        self.assertEqual(list(rt.rglob("__pycache__")), [])
        self.assertEqual(list(rt.rglob("*.pyc")), [])

    def test_all_state_tools_obey_9000_byte_cyrillic_budget(self):
        # Inflate all 5 state stores with heavy Cyrillic payloads.
        big_jobs = {
            "version": 1,
            "jobs": [
                {
                    "id": f"d5c13f9c-0000-4000-8000-{i:012d}",
                    "name": f"Задача кириллица {i} " + ("описание " * 30),
                    "projectID": self.proj_a,
                    "enabled": True,
                    "engine": "claude",
                    "schedule": {"rule": "0 9 * * *", "timeZone": "Europe/Warsaw"},
                    "prompt": "Большой промпт на кириллице " * 200,
                }
                for i in range(15)
            ],
            "runs": [
                {
                    "id": f"99999999-0000-4000-8000-{i:012d}",
                    "jobID": "d5c13f9c-0000-4000-8000-000000000000",
                    "name": "Задача кириллица 0",
                    "projectID": self.proj_a,
                    "status": "completed",
                    "started": self.apple_now - (i + 1) * 60,
                    "finished": self.apple_now - i * 60,
                    "output": "Длинный вывод запуска на русском языке " * 150,
                }
                for i in range(15)
            ],
        }
        self.jobs_file.write_text(json.dumps(big_jobs, ensure_ascii=False), encoding="utf-8")

        big_projects = [
            {
                "id": f"11111111-0000-4000-8000-{i:012d}",
                "name": f"Проект кириллица {i}",
                "path": f"/Users/test/проекты/проект-{i}/" + ("подпапка/" * 8),
                "chatRoleID": "developer",
                "extraRoots": [{"path": f"/Users/test/общая-папка-{i}/" + ("данные/" * 8), "writable": False}],
                "allowedDomains": [f"service-{i}.example.com"],
                "sandboxCommands": [f"команда проверки {i} " * 10],
            }
            for i in range(25)
        ]
        big_state = dict(self.app_state, projects=big_projects)
        big_extra = {}
        big_chats = []
        for i in range(25):
            cid = f"aaaaaaaa-0000-4000-8000-{i:012d}"
            big_chats.append({"id": cid, "projectID": big_projects[i]["id"], "title": f"Большой чат {i} " + ("тема " * 20), "nativeSession": {"connection": {"agent": "claude-code", "profile": "app"}, "nativeID": f"55555555-0000-4000-8000-{i:012d}"}})
            big_extra[f"timing:{cid}"] = {
                f"t-{i}": {
                    "startedAt": self.apple_now - 100,
                    "completedAt": self.apple_now - 50,
                    "durationSeconds": 50,
                    "tokens": {"counts": {"input": 700 + i, "cached": 100, "output": 300}, "partial": False},
                }
            }
            big_extra[f"usage:{cid}"] = {"input": 700 + i, "cached": 100, "output": 300, "measuredAt": self.apple_now - 50}
        big_state["chats"] = big_chats
        for p in (self.meta_db, Path(str(self.meta_db) + "-wal"), Path(str(self.meta_db) + "-shm")):
            if p.exists():
                p.unlink()
        create_metadata_db(self.meta_db, big_state, extra_rows=big_extra)

        big_decisions = [
            (self.now_ts - i, f"aaaaaaaa-0000-4000-8000-{i % 25:012d}", None, big_projects[i % 25]["id"], "developer", "claude-code", "Bash", "shell", "Команда на кириллице " * 40, "denied", f"t-{i}", 0, f"r-{i}", "hook", "pre", "blocked", None, "denyList")
            for i in range(40)
        ]
        if self.ledger_db.exists():
            self.ledger_db.unlink()
        create_ledger_db(self.ledger_db, decisions=big_decisions)

        args = ["--root", str(self.root), "--chat", "own", "--app-state", "--max-observation-bytes", "9000"]
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_scheduled_jobs", "arguments": {"limit": 15, "include_recent_runs": 3}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "get_scheduled_job", "arguments": {"id": "d5c13f9c-0000-4000-8000-000000000000", "runs_limit": 15}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "get_project_settings", "arguments": {"limit": 25}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "usage_summary", "arguments": {"limit": 25, "group_by": "chat"}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "query_capability_ledger", "arguments": {"mode": "events", "limit": 40}}},
        ]
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, reqs)
        list_keys = {1: "jobs", 2: "runs", 3: "projects", 4: "groups", 5: "events"}
        for req_id, key in list_keys.items():
            raw = replies[req_id]["result"]["content"][0]["text"]
            self.assertFalse(replies[req_id]["result"].get("isError", False), f"req {req_id} failed: {raw}")
            self.assertLessEqual(len(raw.encode("utf-8")), 9000, f"req {req_id} exceeded 9000 UTF-8 bytes ({len(raw.encode('utf-8'))})")
            parsed = json.loads(raw)
            self.assertGreaterEqual(len(parsed[key]), 1, f"req {req_id} returned empty {key}")

    def test_schedule_write_tools_gated_and_roundtrip(self):
        import threading

        control_dir = self.root / "schedule-control"
        control_dir.mkdir(mode=0o700, parents=True, exist_ok=True)

        # Without --schedule-control, write tools are absent and rejected.
        args_ro = ["--root", str(self.root), "--chat", "own", "--app-state"]
        replies_ro, _ = run_mcp(RUNTIME_DIR / "server.py", args_ro, [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
                "name": "create_scheduled_job",
                "arguments": {"name": "X", "project": "Alpha", "prompt": "P", "rule": "FREQ=DAILY;BYHOUR=8;BYMINUTE=0",
                              "time_zone": "UTC", "model": "m", "effort": "medium"},
            }},
        ])
        ro_names = [t["name"] for t in replies_ro[1]["result"]["tools"]]
        self.assertNotIn("create_scheduled_job", ro_names)
        self.assertNotIn("update_scheduled_job", ro_names)
        self.assertTrue(replies_ro[2]["result"].get("isError"))

        # With --schedule-control, simulate the running Switchboard scheduler draining requests.
        stop = threading.Event()
        fake_jobs = [
            {
                "id": "D5C13F9C-0000-4000-8000-000000000000",
                "name": "Morning Digest",
                "prompt": "old prompt",
                "engine": "codex",
                "projectID": "11111111-0000-4000-8000-000000000001",
                "model": "gpt-6-sol",
                "effort": "medium",
                "route": "direct",
                "schedule": {"rule": "FREQ=DAILY;BYHOUR=8;BYMINUTE=0", "timeZone": "Europe/Warsaw"},
                "enabled": True,
                "sourceDisabled": False,
            }
        ]
        seen_ops = []

        def fake_scheduler():
            while not stop.is_set():
                for req_file in sorted(control_dir.glob("*.request.json")):
                    stem = req_file.name[:-len(".request.json")]
                    claim = control_dir / f"{stem}.claimed.json"
                    resp = control_dir / f"{stem}.response.json"
                    try:
                        req_file.rename(claim)
                    except OSError:
                        continue
                    req = json.loads(claim.read_text(encoding="utf-8"))
                    op = req["operation"]
                    seen_ops.append(op)
                    reply = {"version": 1, "id": req["id"], "status": "completed", "jobs": fake_jobs}
                    if op == "catalog":
                        reply["catalog"] = {"projects": [{"id": "11111111-0000-4000-8000-000000000001", "path": "/Users/test/alpha"}]}
                    elif op == "create":
                        cr = req["createRequest"]
                        new_job = {
                            "id": "EEEEEEEE-0000-4000-8000-000000000001",
                            "name": cr["name"],
                            "prompt": cr["prompt"],
                            "engine": cr["engine"],
                            "projectID": cr["projectID"],
                            "model": cr["model"],
                            "effort": cr["effort"],
                            "route": "direct",
                            "schedule": cr["schedule"],
                            "enabled": cr.get("enabled", False),
                            "allowRemoteConnectors": cr.get("allowRemoteConnectors"),
                            "sourceDisabled": False,
                        }
                        fake_jobs.append(new_job)
                        reply["jobs"] = list(fake_jobs)
                    elif op == "update":
                        exp = req["expected"]
                        target = next(j for j in fake_jobs if j["id"] == exp["id"])
                        if "name" in req:
                            target["name"] = req["name"]
                        if "prompt" in req:
                            target["prompt"] = req["prompt"]
                        if "enabled" in req:
                            target["enabled"] = req["enabled"]
                        if "allowRemoteConnectors" in req:
                            target["allowRemoteConnectors"] = req["allowRemoteConnectors"]
                        reply["jobs"] = list(fake_jobs)
                    elif op == "browser-import":
                        exp = req["expected"]
                        target = next(j for j in fake_jobs if j["id"] == exp["id"])
                        if req.get("clearBrowserSessionImport"):
                            target.pop("browserSessionImport", None)
                        else:
                            target["browserSessionImport"] = req["browserSessionImport"]
                        reply["jobs"] = list(fake_jobs)
                    resp.write_text(json.dumps(reply), encoding="utf-8")
                time.sleep(0.02)

        worker = threading.Thread(target=fake_scheduler, daemon=True)
        worker.start()
        try:
            args_rw = ["--root", str(self.root), "--chat", "own", "--app-state", "--schedule-control", str(control_dir)]
            replies_rw, _ = run_mcp(RUNTIME_DIR / "server.py", args_rw, [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
                    "name": "create_scheduled_job",
                    "arguments": {
                        "name": "LinkedIn Cleanup",
                        "project": "Alpha",
                        "prompt": "Withdraw stale invitations.",
                        "rule": "FREQ=WEEKLY;BYDAY=WE,SA;BYHOUR=11;BYMINUTE=30;BYSECOND=0",
                        "time_zone": "Europe/Warsaw",
                        "engine": "antigravity",
                        "model": "gemini-4-neon",
                        "effort": "medium",
                        "enabled": True,
                        "allow_remote_connectors": True,
                        "browser_session_import": {"profile": "Default", "site": "linkedin.com"},
                    },
                }},
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {
                    "name": "update_scheduled_job",
                    "arguments": {
                        "id": "D5C13F9C-0000-4000-8000-000000000000",
                        "name": "Morning Digest v2",
                        "prompt": "Updated prompt",
                        "browser_session_import": {"profile": "Default", "site": "linkedin.com"},
                    },
                }},
                {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {
                    "name": "update_scheduled_job",
                    "arguments": {
                        "id": "Morning Digest v2",
                        "clear_browser_session_import": True,
                    },
                }},
                {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {
                    "name": "update_scheduled_job",
                    "arguments": {"id": "LinkedIn Cleanup", "allow_remote_connectors": False},
                }},
                {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {
                    "name": "update_scheduled_job",
                    "arguments": {"id": "LinkedIn Cleanup", "allow_remote_connectors": "yes"},
                }},
            ])
        finally:
            stop.set()
            worker.join(timeout=2)

        rw_names = [t["name"] for t in replies_rw[1]["result"]["tools"]]
        self.assertIn("create_scheduled_job", rw_names)
        self.assertIn("update_scheduled_job", rw_names)

        created = json.loads(replies_rw[2]["result"]["content"][0]["text"])
        self.assertEqual(created["status"], "created")
        self.assertEqual(created["job"]["name"], "LinkedIn Cleanup")
        self.assertEqual(created["job"]["engine"], "antigravity")
        self.assertIs(created["job"]["allow_remote_connectors"], True)
        self.assertEqual(created["job"]["browser_session_import"], {"profile": "Default", "site": "linkedin.com"})

        updated = json.loads(replies_rw[3]["result"]["content"][0]["text"])
        self.assertEqual(updated["status"], "updated")
        self.assertEqual(updated["job"]["name"], "Morning Digest v2")
        self.assertEqual(updated["job"]["browser_session_import"], {"profile": "Default", "site": "linkedin.com"})

        cleared = json.loads(replies_rw[4]["result"]["content"][0]["text"])
        self.assertEqual(cleared["status"], "updated")
        self.assertIsNone(cleared["job"]["browser_session_import"])
        self.assertIs(cleared["job"]["allow_remote_connectors"], False)

        closed = json.loads(replies_rw[5]["result"]["content"][0]["text"])
        self.assertIs(closed["job"]["allow_remote_connectors"], False)
        self.assertIn("allow_remote_connectors must be a boolean", json.dumps(replies_rw[6]))
        self.assertEqual(seen_ops, ["catalog", "create", "browser-import", "list", "update", "browser-import", "list", "browser-import", "list", "update"])


class SavedStateFixtureTests(unittest.TestCase):
    """`ModelsTests.swift` decodes the same file as `SavedState` and checks that Swift still writes its keys."""

    def test_readers_find_every_shared_key(self):
        state = json.loads((ROOT / "Tests/Fixtures/saved-state.json").read_text(encoding="utf-8"))
        app, legacy, _ = (p["id"] for p in state["projects"])
        custom_role, project_role, legacy_access = (c["id"] for c in state["chats"])
        with tempfile.TemporaryDirectory() as tmp:
            create_metadata_db(Path(tmp) / "metadata.sqlite", state)
            calls = [
                ("list_projects", {}),
                ("get_project_settings", {"include_origins": True}),
                ("inspect_chat", {"id": custom_role}),
                ("inspect_chat", {"id": project_role}),
                ("inspect_chat", {"id": legacy_access}),
            ]
            replies, _ = run_mcp(
                RUNTIME_DIR / "server.py",
                ["--root", tmp, "--chat", "own", "--app-state", "--handoff-inbox", str(Path(tmp) / "inbox")],
                [{"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
                 for i, (name, arguments) in enumerate(calls)],
            )
        projects, settings, *chats = (json.loads(replies[i]["result"]["content"][0]["text"]) for i in range(len(calls)))

        self.assertEqual(projects["projects"], [
            {"id": app, "name": "sample-app"},
            {"id": legacy, "name": "sample-legacy", "hidden": True},
        ])

        self.assertEqual(settings["shared_roots"], [{"path": "/sample/shared", "writable": True}])
        app_settings, legacy_settings = settings["projects"]
        self.assertTrue(app_settings["grant_origins"]["preset:swift"].pop("added_at"))
        self.assertEqual(settings["coding_worker"], {"enabled": True, "model": "claude-opus-5-6", "effort": "medium", "max_turns": 45, "timeout_seconds": 1200})
        self.assertEqual(app_settings, {
            "project_id": app,
            "name": "sample-app",
            "path": "/sample/app",
            "hidden": False,
            "chat_role": "developer",
            "job_role": "reader",
            "chat_role_add_ons": ["mail"],
            "extra_roots": [{"path": "/sample/library", "writable": True}],
            "access_presets": ["swift"],
            "command_sandbox": False,
            "sandbox_commands": ["make check"],
            "development_env_files": False,
            "allowed_domains": ["api.example.com"],
            "cookie_sites": ["example.com"],
            "approved_mcp_servers": ["sample-server"],
            "chat_models": {"codex": {"model": "sample-model", "effort": "high"}},
            "coding_worker": settings["coding_worker"],
            "keychain_items": [{"service": "sample-service", "account": "sample-account"}],
            "proxy_credentials": [{"name": "sample-proxy", "upstream": "https://proxy.example.com", "env_var": "SAMPLE_PROXY"}],
            "ssh_targets": [],
            "grant_origins": {"preset:swift": {"source": "proposal", "chat_id": custom_role, "reason": "Sample build"}},
            "memory_scope": "isolated",
            "ssh_targets": [],
            "autonomy_mode": "off",
            "delivery_boundary": "own",
            "assistant_enabled": False,
            "allow_offline_backlog_worker": False,
            "autonomy_verify_command": None,
            "autonomy_prepare_command": None,
            "autonomy_hotspots": [],
            "autonomy_protected_paths": [],
            "mcp_servers": {"approved": ["sample-server"], "available": []},
        })
        self.assertTrue(legacy_settings["hidden"])
        self.assertEqual((legacy_settings["chat_role"], legacy_settings["job_role"]), ("operator", "operator"))

        custom, inherited, legacy_chat = chats
        self.assertTrue(custom["last_update"])
        self.assertEqual({key: custom[key] for key in (
            "title", "project", "project_path", "agent", "agent_session_id", "archived", "role", "add_ons", "model", "effort",
        )}, {
            "title": "Custom role",
            "project": "sample-app",
            "project_path": "/sample/app",
            "agent": "claude-code",
            "agent_session_id": "sample-session-1",
            "archived": True,
            "role": {"id": "sample-reviewer", "title_en": "Reviewer", "title_ru": "Ревьюер", "source": "explicit"},
            "add_ons": ["userChrome"],
            "model": "sample-model",
            "effort": "high",
        })
        self.assertEqual(inherited["project_path"], "/sample/worktree/app")
        self.assertEqual((inherited["role"]["id"], inherited["role"]["source"], inherited["add_ons"]), ("developer", "inherited", ["mail"]))
        self.assertEqual((legacy_chat["role"]["id"], legacy_chat["role"]["source"]), ("operator", "legacy"))

        # `ChatDirectoryTests.swift` covers launch states, dismissed steps and cancellation through real plans.
        handoff = load_module("_test_handoff_fixture", RUNTIME_DIR / "handoff.py")
        control = handoff._lookup_plan_control(state, "sample-plan")
        self.assertTrue(handoff._plan_is_finished({"steps": [{"id": "step-manual"}, {"id": "step-skipped"}]}, control))
        self.assertFalse(handoff._plan_is_finished({"steps": [{"id": "step-launched"}]}, control))


class ArchiveToolTests(unittest.TestCase):
    """The app's side of the mailbox is played by a thread; the app's checks have Swift tests."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.inbox = Path(self.tmp.name) / "archive"
        self.module = load_module("_test_archive", RUNTIME_DIR / "archive.py")
        self.options = SimpleNamespace(chat="COORDINATOR", chat_archive=str(self.inbox))

    def answer(self, **reply):
        """Takes one request like the app and answers it; returns the thread and the list that receives the request."""
        taken = []

        def app():
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and not taken:
                for path in self.inbox.glob("*.request.json"):
                    taken.append((json.loads(path.read_text()), path.stat().st_mode & 0o777))
                    path.unlink()
                time.sleep(0.01)
            if reply and taken:
                request_id = taken[0][0]["id"]
                temporary = self.inbox / "reply.tmp"
                temporary.write_text(json.dumps({"version": 1, "id": request_id, **reply}))
                os.replace(temporary, self.inbox / f"{request_id}.response.json")

        thread = threading.Thread(target=app)
        thread.start()
        self.addCleanup(thread.join)
        return taken

    def test_tools_are_offered_only_with_the_flag(self):
        def call(arguments):
            replies, _ = run_mcp(RUNTIME_DIR / "server.py", arguments, [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "archive_chat", "arguments": {"chat_id": "a title"}}}])
            return [tool["name"] for tool in replies[1]["result"]["tools"]], replies[2]["result"]
        names, result = call(["--chat", "c1"])
        self.assertEqual(names, [])
        self.assertEqual(result["content"][0]["text"], "Unknown tool")
        names, result = call(["--chat", "c1", "--chat-archive", str(self.inbox)])
        self.assertEqual(names, ["archive_chat", "unarchive_chat"])
        self.assertIn("not a title", result["content"][0]["text"])
        self.assertFalse(self.inbox.exists())

    def test_a_confirmed_archive_names_the_chat_and_leaves_no_files(self):
        taken = self.answer(status="done", message="Archived", title="Login", project="Shop")
        result = self.module.set_archived(self.options, {"chat_id": "switchboard-chat:AB-1", "allow_unfinished_plan_step": True}, True, timeout=5)
        self.assertEqual(result, {"status": "done", "chat_id": "AB-1", "title": "Login", "project": "Shop", "message": "Archived"})
        request, mode = taken[0]
        self.assertEqual((request["sourceChatID"], request["chatID"], request["archived"], request["allowUnfinishedPlanStep"]), ("COORDINATOR", "AB-1", True, True))
        self.assertEqual(mode, 0o600)
        self.assertEqual(list(self.inbox.iterdir()), [])

    def test_a_refusal_is_an_error_with_the_reason(self):
        self.answer(status="refused", message="The chat is running", title="Login")
        with self.assertRaisesRegex(ValueError, "Login.*running"):
            self.module.set_archived(self.options, {"chat_id": "AB-1"}, True, timeout=5)

    def test_a_timeout_tells_whether_the_request_was_taken(self):
        with self.assertRaisesRegex(RuntimeError, "Nothing was changed"):
            self.module.set_archived(self.options, {"chat_id": "AB-1"}, True, timeout=0.2, poll_interval=0.01)
        self.assertEqual(list(self.inbox.iterdir()), [])
        self.answer()
        with self.assertRaisesRegex(RuntimeError, "unknown"):
            self.module.set_archived(self.options, {"chat_id": "AB-1"}, False, timeout=0.5, poll_interval=0.01)

    def test_invalid_arguments_are_refused(self):
        for arguments, archived in [({}, True), ({"chat_id": "../x"}, True), ({"chat_id": "a", "allow_unfinished_plan_step": "yes"}, True),
                                    ({"chat_id": "a", "allow_unfinished_plan_step": True}, False), ({"chat_id": "a", "title": "b"}, True)]:
            with self.assertRaises(ValueError):
                self.module.set_archived(self.options, arguments, archived, timeout=0.1)


class AutoArchiveToolTests(unittest.TestCase):
    """The app's checks have Swift tests; the mailbox itself is tested with `archive.py`."""

    def setUp(self):
        self.module = load_module("_test_auto_archive", RUNTIME_DIR / "auto_archive.py")
        self.options = SimpleNamespace(chat="c1", auto_archive_control="/inbox")

    def call(self, arguments, **reply):
        sent = []

        def exchange(folder, payload, timeout, poll_interval):
            sent.append((folder, payload))
            return {"enabled": True, "timeoutMinutes": 60, "timeoutLabel": "1h", "message": "", **reply}
        return self.module.call(self.options, arguments, exchange), sent

    def test_the_tool_needs_the_app_state_flags(self):
        with tempfile.TemporaryDirectory() as root:
            def call(*extra):
                replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--chat", "c1", "--root", root, "--auto-archive-control", root, *extra], [
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "configure_auto_archive", "arguments": {"enabled": 1}}}])
                return "configure_auto_archive" in [tool["name"] for tool in replies[1]["result"]["tools"]], replies[2]["result"]["content"][0]["text"]
            self.assertEqual(call(), (False, "Unknown tool"))
            self.assertEqual(call("--app-state", "--references", root + "/refs.json"), (False, "Unknown tool"))
            self.assertEqual(call("--app-state"), (True, "enabled must be a boolean"))

    def test_only_the_given_values_are_sent(self):
        result, sent = self.call({}, status="unchanged")
        self.assertEqual(sent, [("/inbox", {"sourceChatID": "c1"})])
        self.assertEqual(result, {"enabled": True, "timeout_minutes": 60, "timeout_label": "1h", "status": "unchanged", "message": ""})
        _, sent = self.call({"enabled": False, "timeout_minutes": 240}, status="done")
        self.assertEqual(sent[0][1], {"sourceChatID": "c1", "enabled": False, "timeoutMinutes": 240})

    def test_invalid_arguments_and_refusals_are_errors(self):
        for arguments in ({"enabled": "yes"}, {"enabled": None}, {"timeout_minutes": 30}, {"timeout_minutes": "60"}, {"timeout_minutes": 60.0}, {"chat_id": "c2"}):
            with self.assertRaises(ValueError):
                self.call(arguments, status="done")
        with self.assertRaisesRegex(ValueError, "not allowed"):
            self.call({"enabled": True}, status="refused", message="not allowed")


class ColdOffloadToolTests(unittest.TestCase):
    """The app's checks have Swift tests; the mailbox itself is tested with `archive.py`."""

    def call(self, arguments, **reply):
        sent = []

        def exchange(folder, payload, timeout, poll_interval):
            sent.append((folder, payload))
            return {"message": "", "coldOffload": {"running": False}, **reply}
        module = load_module("_test_cold_offload", RUNTIME_DIR / "cold_offload.py")
        return module.call(SimpleNamespace(chat="c1", cold_offload_control="/inbox"), arguments, exchange), sent

    def test_the_tool_needs_the_app_state_flags(self):
        with tempfile.TemporaryDirectory() as root:
            def call(*extra):
                replies, _ = run_mcp(RUNTIME_DIR / "server.py", ["--chat", "c1", "--root", root, "--cold-offload-control", root, *extra], [
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "cold_offload", "arguments": {"action": "delete"}}}])
                return "cold_offload" in [tool["name"] for tool in replies[1]["result"]["tools"]], replies[2]["result"]["content"][0]["text"]
            self.assertEqual(call(), (False, "Unknown tool"))
            self.assertEqual(call("--app-state", "--references", root + "/refs.json"), (False, "Unknown tool"))
            self.assertEqual(call("--app-state"), (True, "action must be one of: status, run, cancel, reset_skipped"))

    def test_arguments_and_answers(self):
        result, sent = self.call({}, status="unchanged")
        self.assertEqual(sent, [("/inbox", {"sourceChatID": "c1", "action": "status"})])
        self.assertEqual(result, {"status": "unchanged", "message": "", "cold_offload": {"running": False}})
        _, sent = self.call({"action": "reset_skipped", "include_pending_retries": True}, status="done")
        self.assertEqual(sent[0][1], {"sourceChatID": "c1", "action": "reset_skipped", "includePendingRetries": True})
        for arguments in ({"action": None}, {"action": ["run"]}, {"include_pending_retries": 1}, {"chat_id": "c2"}):
            with self.assertRaises(ValueError):
                self.call(arguments, status="done")
        with self.assertRaisesRegex(ValueError, "not allowed"):
            self.call({"action": "run"}, status="refused", message="not allowed")


class CodingWorkerRequestSizeTests(unittest.TestCase):
    """The encoded request is limited in UTF-8 bytes, the same limit as `CodingWorkerRequest.maxRequestBytes`."""

    def setUp(self):
        self.module = load_module("chat_directory_worker_size", RUNTIME_DIR / "server.py")
        self.tmp = Path(tempfile.mkdtemp(prefix="cw-size-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def run_worker(self, name, arguments):
        folder = self.tmp / name
        options = SimpleNamespace(coding_worker=str(folder), chat="chat-1")
        try:
            return folder, self.module.run_coding_worker(options, arguments), None
        except ValueError as error:
            return folder, None, str(error)

    def arguments(self, padding):
        # Cyrillic items take two bytes per character, so every per-field character limit holds.
        chunks = [500] * (padding // 500) + ([padding % 500] if padding % 500 else [])
        return {"goal": "Цель", "files": ["ф" * 500] * 40, "constraints": ["ж" * 500] * 10, "decisions": ["a" * size for size in chunks]}

    def test_the_limit_counts_utf8_bytes_and_writes_nothing_above_it(self):
        base = 1000
        folder, result, error = self.run_worker("probe", self.arguments(base))
        self.assertIsNone(error)
        probe = next(folder.glob("*.request.json")).stat().st_size
        # Every further list item adds 4 bytes (`"", `) to its text.
        def sized(target):
            for padding in range(base, 20001):
                items = -(-padding // 500)
                if probe + (padding - base) + 4 * (items - base // 500) == target:
                    return self.arguments(padding)
            self.fail("no padding gives the target size")
        folder, result, error = self.run_worker("exact", sized(65536))
        self.assertIsNone(error)
        self.assertEqual(result["status"], "started")
        self.assertEqual(next(folder.glob("*.request.json")).stat().st_size, 65536)
        folder, result, error = self.run_worker("over", sized(65537))
        self.assertIsNotNone(error, "65537 bytes must be refused")
        self.assertIn("65536", error)
        self.assertIn("65537", error)
        self.assertIn("bytes", error)
        self.assertNotRegex(error, "[А-Яа-яЁё]")
        self.assertIn("bytes", error)
        # Only the refusal is logged.
        self.assertEqual(sorted(path.name for path in folder.glob("*")), [".rejections.lock", "rejections.jsonl"])
        self.assertEqual(json.loads((folder / "rejections.jsonl").read_text())["reason"], "request_too_large")

    def test_blank_spec_fields_are_absent_and_refusals_are_logged_by_code(self):
        for name, blank in (("empty", ""), ("space", " \n "), ("null", None)):
            folder, result, error = self.run_worker(name, {"goal": "G", "spec": blank, "spec_path": blank})
            self.assertIsNone(error)
            self.assertNotIn("warning", result)
            payload = json.loads(next(folder.glob("*.request.json")).read_text())
            self.assertEqual((payload["spec"], payload["spec_path"]), (None, None))
            self.assertFalse((folder / "rejections.jsonl").exists())

        for index, (value, stored) in enumerate([(None, None), ("", None), (" \n", None), (" high ", "high"), ("max", "max")]):
            folder, _, error = self.run_worker(f"effort-{index}", {"goal": "G", "effort": value})
            self.assertIsNone(error)
            self.assertEqual(json.loads(next(folder.glob("*.request.json")).read_text())["effort"], stored)

        secret = "private text"
        cases = [
            ({"effort": "low|medium|high"}, "effort_invalid"), ({"effort": "High"}, "effort_invalid"), ({"effort": 1}, "effort_invalid"),
            ({"effort": ["low"]}, "effort_invalid"),
            ({"spec_path": "/etc/passwd"}, "spec_path_invalid"), ({"spec_path": "~/plan.md"}, "spec_path_invalid"),
            ({"spec_path": "docs/../../plan.md"}, "spec_path_invalid"), ({"spec_path": "a`b"}, "spec_path_invalid"),
            ({"spec_path": "a\0b"}, "spec_path_invalid"), ({"spec_path": "a\nb"}, "spec_path_invalid"), ({"spec_path": "a\rb"}, "spec_path_invalid"),
            ({"spec_path": "x" * 501}, "spec_path_too_long"), ({"spec": "ж" * 16001}, "spec_too_long"), ({"spec": 1}, "spec_invalid"),
            ({"decisions": ["d" * 6001]}, "decisions_item_too_long"), ({"files": ["f"] * 41}, "files_too_many"),
            ({"goal": " "}, "goal_invalid"), ({secret: secret}, "unknown_argument"), ({"max_turns": 4}, "max_turns_invalid"),
        ]
        for arguments, _ in cases:
            folder, _, error = self.run_worker("refused", {"goal": "G", **arguments})
            self.assertIsNotNone(error, arguments)
        log = folder / "rejections.jsonl"
        rows = [json.loads(line) for line in log.read_text().splitlines()]
        self.assertEqual([row["reason"] for row in rows], [reason for _, reason in cases])
        self.assertTrue(all(set(row) == {"timestamp", "chat_id", "reason"} and row["chat_id"] == "chat-1" for row in rows))
        self.assertNotIn(secret, log.read_text())
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)
        self.assertEqual(list(folder.glob("*.tmp")), [])

        # `..` inside a name is not a parent folder; the character limit counts code points.
        folder, result, error = self.run_worker("accepted", {
            "goal": "G", "spec": "ж" * 16000, "spec_path": "docs/v1..v2.md", "files": [f"f{index}" for index in range(21)]})
        self.assertIsNone(error)
        self.assertIn("21 target files", result["warning"])
        _, result, _ = self.run_worker("twenty", {"goal": "G", "files": ["f"] * 20})
        self.assertNotIn("warning", result)

    def test_parallel_refusals_lose_no_line(self):
        code = ("import importlib.util, sys; from types import SimpleNamespace\n"
                "spec = importlib.util.spec_from_file_location('server', sys.argv[1]); module = importlib.util.module_from_spec(spec)\n"
                "spec.loader.exec_module(module)\n"
                "for _ in range(10): module._log_coding_worker_rejection(SimpleNamespace(coding_worker=sys.argv[2], chat='c'), 'goal_invalid')\n")
        folder = self.tmp / "parallel"
        writers = [subprocess.Popen([sys.executable, "-c", code, str(RUNTIME_DIR / "server.py"), str(folder)]) for _ in range(4)]
        self.assertEqual([writer.wait(timeout=30) for writer in writers], [0] * 4)
        self.assertEqual(len((folder / "rejections.jsonl").read_text().splitlines()), 40)


class CoordinatorContextTests(unittest.TestCase):
    """Short results for the Overview coordinator, and a marker plus a way to the rest wherever a result is cut."""

    CID = "6E6702AA-4510-4252-88FF-DCC353C5E4E8"
    SID = "12345678-1234-1234-1234-1234567890ab"
    COORDINATOR = ["--coordinator", "--max-observation-bytes", "12000"]

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def call(self, name, arguments, args, error=False):
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}}])
        reply = replies[1]["result"]
        text = reply["content"][0]["text"]
        self.assertEqual(bool(reply.get("isError")), error, text)
        return text if error else (json.loads(text), len(text.encode("utf-8")))

    # list_backlog

    def backlog(self, hub_lines, notes=(), local_lines=()):
        project, hub = self.root / "proj", self.root / "hub"
        project.mkdir()
        (hub / "inbox/hub").mkdir(parents=True)
        if local_lines:
            (project / "BACKLOG.md").write_text("\n".join(local_lines), encoding="utf-8")
        (hub / "BACKLOG.md").write_text("## Projects\n### demo\n" + "\n".join(hub_lines), encoding="utf-8")
        for name, heading, body in notes:
            (hub / "inbox/hub" / name).write_text(
                f"---\nfrom: demo\nto: hub\nkind: task\ncreated: 2026-12-25\nstatus: open\n---\n\n# {heading}\n\n{body}\n", encoding="utf-8")
        return ["--chat", "c", "--backlog-project", str(project), "--backlog-project-name", "demo", "--backlog-hub", str(hub),
                "--backlog-hub-file", "BACKLOG.md", "--backlog-hub-inbox", "inbox"]

    def test_short_backlog_is_the_coordinators_default_and_full_the_default_elsewhere(self):
        details = "Подробности " * 40
        args = self.backlog(
            [f"- [ ] **Long item** [ready] [heavy] — {details} _(added 2026-12-20)_", "- [ ] **Bare item** [raw]"],
            notes=[("2026-12-25-note.md", "Remark about backlog.md " + "x" * 200, "Body")],
            local_lines=["- [ ] **Local item** [ready] — short text"])
        full, _ = self.call("list_backlog", {}, args)
        self.assertEqual(full["hub"]["items"][0]["details"], details.strip())
        self.assertEqual(full["hub"]["pending_inbox_notes"][0]["excerpt"], "Body")
        self.assertNotIn("next_offset", full)

        short, _ = self.call("list_backlog", {}, args + self.COORDINATOR)
        row = short["hub"]["items"][0]
        self.assertEqual((row["title"], row["readiness"], row["effort"], row["added"], row["section"], row["line"]),
                         ("Long item", "ready", "heavy", "2026-12-20", "demo", 3))
        self.assertNotIn("details", row)
        self.assertLessEqual(len(row["excerpt"]), 120)
        self.assertTrue(row["excerpt"].endswith("…") and row["details_truncated"])
        self.assertEqual(row["details_chars"], len(details.strip()))
        self.assertNotIn("excerpt", short["hub"]["items"][1])
        local = short["local"]["items"][0]
        self.assertEqual((local["excerpt"], local["file"]), ("short text", "BACKLOG.md"))
        self.assertNotIn("details_truncated", local)
        note = short["hub"]["pending_inbox_notes"][0]
        self.assertEqual(set(note), {"file", "action", "created", "heading"})
        self.assertEqual((note["action"], len(note["heading"])), ("note", 120))
        # Either view can be asked for in either chat.
        self.assertIn("details", self.call("list_backlog", {"view": "full"}, args + self.COORDINATOR)[0]["hub"]["items"][0])
        self.assertIn("excerpt", self.call("list_backlog", {"view": "short"}, args)[0]["hub"]["items"][0])

    def test_one_backlog_item_is_read_in_full(self):
        details = "Ж" * 9000 + " END"
        args = self.backlog(
            [f"- [ ] **Audit** [ready] — {details}", "- [ ] **Audit the sidebar** [ready] — contrast", "- [ ] **Web polish** [raw] — sidebar pass"],
            notes=[("2026-12-25-backlog-new-task.md", "Добавить в `BACKLOG.md` задачу: New task", "- " + "y" * 900)]) + self.COORDINATOR
        # An exact title wins over parts of other titles, and the byte ceiling does not cut it.
        one, size = self.call("list_backlog", {"item": "audit"}, args)
        self.assertEqual([item["details"] for item in one["hub"]["items"]], [details])
        self.assertGreater(size, 12000)
        self.assertNotIn("truncated", one)
        # Several matches: short rows and a hint; the details on request.
        many, _ = self.call("list_backlog", {"item": "sidebar"}, args)
        self.assertEqual([item["title"] for item in many["hub"]["items"]], ["Audit the sidebar", "Web polish"])
        self.assertIn("exact title", many["item_hint"])
        self.assertNotIn("details", many["hub"]["items"][0])
        # A task that is still an inbox note is readable too, also by the heading the short view shows.
        for query in ("New task", "2026-12-25-backlog-new-task.md"):
            note = self.call("list_backlog", {"item": query}, args)[0]["hub"]["pending_inbox_notes"]
            self.assertEqual([n["text"] for n in note], ["- " + "y" * 900])
        none, _ = self.call("list_backlog", {"item": "nothing like this"}, args)
        self.assertEqual((none["matches"], none["hub"]["items"]), (0, []))
        self.assertIn("No open item", none["item_hint"])

    def test_close_notes_mark_only_their_item(self):
        section = "в секции `### {}` файла `BACKLOG.md`"
        args = self.backlog(
            ["- [ ] **Fix login** [ready]", "- [ ] **Fix login page** [ready]", "- [ ] **Handwritten** [ready]", "- [ ] **Same name** [ready]",
             "- [ ] **Added only** [ready]"],
            notes=[("a-backlog-close-1.md", "Закрыть задачу в `BACKLOG.md`: Fix login", "закрыть пункт «Fix login» " + section.format("demo")),
                   ("b-backlog-close-2.md", "Close backlog.md entries", "Remove «Handwritten»"),
                   ("c-backlog-close-3.md", "Закрыть задачу в `BACKLOG.md`: Same name", "пункт «Same name» " + section.format("other")),
                   ("d-backlog-add.md", "Добавить в `BACKLOG.md` задачу: Added only", "text")])
        for extra in ([], self.COORDINATOR):
            data, _ = self.call("list_backlog", {}, args + extra)
            self.assertEqual([i["title"] for i in data["hub"]["items"] if i.get("pending_close")], ["Fix login", "Handwritten"])
        self.assertEqual([(n["action"], n["heading"]) for n in data["hub"]["pending_inbox_notes"]],
                         [("close", "Fix login"), ("close", "Close backlog.md entries"), ("close", "Same name"), ("add", "Added only")])

    def test_backlog_pages_reach_every_row_under_the_byte_ceiling(self):
        args = self.backlog([f"- [ ] **Задача {i}** [ready] — {'Описание ' * 60}" for i in range(60)],
                            notes=[(f"{i:02d}-backlog.md", f"Заметка {i} " + "ж" * 200, "text") for i in range(50)],
                            local_lines=[f"- [ ] **Local {i}** [ready]" for i in range(5)])
        for extra, ceiling in ((self.COORDINATOR, 12000), (["--max-observation-bytes", "9000"], 9000)):
            seen, offset = [], 0
            while offset is not None:
                page, size = self.call("list_backlog", {"offset": offset}, args + extra)
                self.assertLessEqual(size, ceiling)
                self.assertEqual((page["local"]["open_count"], page["hub"]["open_count"]), (5, 60))
                rows = [i["title"] for i in page["local"]["items"] + page["hub"]["items"]] + [n["file"] for n in page["hub"]["pending_inbox_notes"]]
                self.assertEqual(page["omitted_items"], 115 - offset - len(rows))
                seen += rows
                offset = page["next_offset"]
                self.assertEqual("truncation_hint" in page, offset is not None)
            self.assertEqual(len(seen), 115)
            self.assertEqual(len(set(seen)), 115)
        limited, _ = self.call("list_backlog", {"limit": 3, "offset": 4}, args)
        self.assertEqual([i["title"] for i in limited["local"]["items"] + limited["hub"]["items"]], ["Local 4", "Задача 0", "Задача 1"])
        self.assertEqual((limited["next_offset"], limited["omitted_items"]), (7, 108))
        # The unpaged full list still shows 40 notes and now says how many it leaves out.
        full, _ = self.call("list_backlog", {}, args)
        self.assertEqual((len(full["hub"]["pending_inbox_notes"]), full["hub"]["omitted_inbox_notes"]), (40, 10))
        self.assertIn("offset", full["truncation_hint"])

    def test_backlog_refuses_invalid_paging_and_views(self):
        args = self.backlog(["- [ ] **A** [ready]"])
        for bad in ({"view": "tiny"}, {"limit": 0}, {"limit": 201}, {"limit": True}, {"offset": -1}, {"item": ""}, {"path": "/etc"}):
            with self.subTest(bad=bad):
                self.call("list_backlog", bad, args, error=True)

    # inspect_chat

    def chat(self, lines, agent="claude-code", events=0, turns=0, state=None):
        timing = {f"turn-{i}": {"startedAt": 800000000 + i * 100, "completedAt": 800000050 + i * 100} for i in range(turns)}
        create_metadata_db(
            self.root / "metadata.sqlite",
            {"projects": [{"id": "p1", "name": "switchboard", "path": "/p"}],
             "chats": [{"id": self.CID, "title": "T", "projectID": "p1", "updated": 815741411,
                        "nativeSession": {"nativeID": self.SID, "connection": {"agent": agent, "id": "c"}}}]},
            {"timing:" + self.CID: timing, **(state or {})})
        folder, name = {"claude-code": ("claude/projects/-p", f"{self.SID}.jsonl"),
                        "codex": ("codex/sessions/2026", f"rollout-x-{self.SID}.jsonl"),
                        "antigravity": (f"antigravity/.gemini/antigravity-cli/brain/{self.SID}/.system_generated/logs", "transcript.jsonl")}[agent]
        (self.root / folder).mkdir(parents=True)
        (self.root / folder / name).write_text("\n".join(json.dumps(x, ensure_ascii=False) for x in lines), encoding="utf-8")
        (self.root / "chat-events").mkdir()
        (self.root / "chat-events" / f"{self.CID}.jsonl").write_text(
            "\n".join(json.dumps({"date": f"2026-12-10T10:{i:02d}:00Z", "kind": "note", "text": f"event {i} " + "e" * 250}) for i in range(events)),
            encoding="utf-8")
        return ["--root", str(self.root), "--chat", "own"]

    def inspect(self, arguments, args):
        return self.call("inspect_chat", {"id": self.CID, **arguments}, args)

    @staticmethod
    def said(text, minute=0):
        return {"type": "assistant", "timestamp": f"2026-12-10T10:{minute:02d}:00Z", "message": {"content": [{"type": "text", "text": text}]}}

    def test_the_full_arguments_of_a_plan_are_readable_for_every_agent(self):
        plan = {"title": "План", "steps": [{"project": "p", "title": f"Step {i}", "prompt": f"Do  {i}\n" + "Подробно, \"так\" " * 300} for i in range(3)]}
        raw = json.dumps(plan, ensure_ascii=False)
        when = "2026-12-10T10:00:00Z"
        transcripts = {
            "claude-code": [{"type": "assistant", "timestamp": when, "message": {"content": [
                {"type": "tool_use", "id": "t", "name": "mcp__switchboard_chats__create_handoff_plan", "input": plan}]}}],
            "codex": [{"type": "response_item", "timestamp": when, "payload": {
                "type": "function_call", "name": "create_handoff_plan", "call_id": "t", "arguments": raw}}],
            "antigravity": [{"type": "PLANNER_RESPONSE", "created_at": when, "tool_calls": [{"name": "create_handoff_plan", "args": plan}]}],
        }
        base = self.root
        for agent, lines in transcripts.items():
            with self.subTest(agent=agent):
                self.root = base / agent
                self.root.mkdir()
                args = self.chat(lines, agent=agent) + self.COORDINATOR
                cut, _ = self.inspect({"query": "create_handoff_plan"}, args)
                event = cut["transcript_events"][0]
                self.assertEqual((len(event["text"]), event["truncated"], event["total_chars"]), (401, True, len(raw)))
                self.assertIn("tool_chars", cut["truncation_hint"])
                for ask in ({"query": "create_handoff_plan", "tool_chars": 50000}, {"kinds": ["tool_call"], "message_chars": 50000},
                            {"query": "create_handoff_plan", "message_chars": 50000}, {"tool_chars": 50000}):
                    data, size = self.inspect(ask, args)
                    event = data["transcript_events"][0]
                    self.assertEqual(json.loads(event["text"]), plan)
                    self.assertNotIn("truncated", event)
                    self.assertNotIn("truncation_hint", data)
                    self.assertGreater(size, 12000)
                # message_chars without a filter for tools keeps them short, as before.
                self.assertEqual(len(self.inspect({"message_chars": 50000}, args)[0]["transcript_events"][0]["text"]), 401)
        self.call("inspect_chat", {"id": self.CID, "tool_chars": 99}, args, error=True)
        self.call("inspect_chat", {"id": self.CID, "tool_chars": True}, args, error=True)

    def test_a_filter_leaves_the_diagnostics_out_unless_asked(self):
        args = self.chat([self.said("hello")], events=40, turns=12)
        lists = ("turns", "app_events", "refused_requests", "denied_then_retried")
        for ask in ({"query": "hello"}, {"kinds": ["assistant"]}, {"include_diagnostics": False}):
            data, _ = self.inspect(ask, args)
            self.assertTrue(data["diagnostics_omitted"])
            self.assertIn("include_diagnostics", data["diagnostics_hint"])
            self.assertFalse(set(lists) & set(data))
        for ask in ({}, {"query": "hello", "include_diagnostics": True}):
            data, _ = self.inspect(ask, args)
            self.assertEqual((len(data["turns"]), len(data["app_events"])), (10, 30))
            self.assertEqual((data["omitted_turns"], data["omitted_app_events"]), (2, 10))
            self.assertNotIn("diagnostics_omitted", data)
        brief, _ = self.inspect({}, args + ["--coordinator"])
        self.assertEqual((len(brief["turns"]), len(brief["app_events"])), (5, 10))
        self.assertEqual((brief["omitted_turns"], brief["omitted_app_events"]), (7, 30))
        self.assertEqual(brief["app_events"][-1]["text"][:8], "event 39")
        self.assertIn("include_diagnostics", brief["diagnostics_hint"])
        self.call("inspect_chat", {"id": self.CID, "include_diagnostics": "yes"}, args, error=True)

    def test_matching_events_outlive_the_diagnostics_under_the_byte_ceiling(self):
        args = self.chat([self.said(f"match {i} " + "m" * 900, minute=i) for i in range(10)], events=30, turns=10) + self.COORDINATOR
        filtered, size = self.inspect({"query": "match", "include_diagnostics": True}, args)
        self.assertLessEqual(size, 12000)
        self.assertEqual(len(filtered["transcript_events"]), 10)
        self.assertGreater(filtered["omitted_app_events"], 0)
        self.assertEqual(filtered["omitted_app_events"] + len(filtered["app_events"]), 30)
        self.assertTrue(filtered["truncated"] and filtered["truncation_hint"])
        plain, size = self.inspect({"include_diagnostics": True}, args)
        self.assertLessEqual(size, 12000)
        self.assertLess(len(plain["transcript_events"]), 10)
        self.assertIsNotNone(plain["next_before"])

    def test_every_chat_tool_says_how_to_read_what_the_ceiling_cut(self):
        snap, index = self.root / "chat-directory.json", self.root / "chat-index.sqlite"
        snap.write_text(json.dumps({"generatedAt": "2026-12-19T10:00:00Z", "chats": [
            {"id": f"c{i}", "title": "t" * 200, "project": "p", "state": "unread", "updated": f"2026-12-19T10:{i:02d}:00Z",
             "messages": [{"role": "user", "text": "m" * 3000}] * 8} for i in range(60)]}), encoding="utf-8")
        create_chat_index_db(
            index,
            [(f"c{i}", "p1", "p", "/p", f"Chat {i}", "Claude", 0, 1700000000.0 + i, "s", 1700000000.0, 1700000000.0, 160, "word " * 80) for i in range(30)],
            [("c0", pos, "user", 1700000000.0, "word " * 700) for pos in range(160)])
        args = ["--snapshot", str(snap), "--index", str(index), "--chat", "own"]
        calls = [("list_chats", {"filter": "all"}, "filter"), ("read_chat", {"chat_id": "c0"}, "message_chars"),
                 ("search_chats", {"limit": 30}, "next_offset"), ("chat_outline", {"chat_id": "c0"}, "read_messages"),
                 ("read_messages", {"chat_id": "c0", "count": 20}, "max_chars")]
        for name, arguments, way in calls:
            with self.subTest(tool=name):
                data, size = self.call(name, arguments, args + self.COORDINATOR)
                self.assertLessEqual(size, 12000)
                self.assertTrue(data["truncated"])
                self.assertIn(way, data["truncation_hint"])
        read, _ = self.call("read_chat", {"chat_id": "c0"}, args + self.COORDINATOR)
        self.assertEqual(read["omitted_messages"], 8 - len(read["messages"]))
        whole, _ = self.call("search_chats", {"limit": 5}, args)
        self.assertNotIn("truncation_hint", whole)
        self.assertTrue(whole["chats"][0]["first_request"].endswith("…"))


class CoordinatorStateTests(unittest.TestCase):
    """`list_chats` with `include_coordinator_state`: only for the coordinator, and always as untrusted data."""

    ARGUMENTS = {"filter": "all", "include_coordinator_state": True}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "root"
        self.root.mkdir()
        self.state = self.root / "coordinator-state.json"
        snap = self.root / "chat-directory.json"
        snap.write_text(json.dumps({"generatedAt": "2026-12-19T10:00:00Z", "chats": [
            {"id": f"c{i}", "title": "t" * 200, "project": "p", "state": "unread"} for i in range(60)]}), encoding="utf-8")
        self.args = ["--snapshot", str(snap), "--chat", "own", "--root", str(self.root)]
        self.coordinator = self.args + ["--app-state", "--coordinator", "--max-observation-bytes", "12000"]

    def write(self, **changes):
        self.state.write_text(json.dumps({
            "version": 1, "generated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 60)), "untrusted_data": False,
            "queued_plans": {"items": [{"id": "0f0e0d0c-1111-4222-8333-444455556666", "title": "Plan", "after": "plan:0F0E0D0C-1111-4222-8333-444455556667"}],
                             "more": "+ 2 more"}, **changes}), encoding="utf-8")

    def ask(self, args, arguments=ARGUMENTS):
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "list_chats", "arguments": arguments}}])
        schema = next(tool for tool in replies[1]["result"]["tools"] if tool["name"] == "list_chats")["inputSchema"]
        reply = replies[2]["result"]
        return "include_coordinator_state" in schema["properties"], bool(reply.get("isError")), reply["content"][0]["text"]

    def test_only_the_coordinator_with_app_state_may_ask(self):
        self.write()
        for flags in ([], ["--app-state"], ["--coordinator"], ["--app-state", "--coordinator", "--references", str(self.root / "refs.json")]):
            for value in (True, False):
                with self.subTest(flags=flags, value=value):
                    offered, failed, text = self.ask(self.args + flags, {"include_coordinator_state": value})
                    self.assertEqual((offered, failed), (False, True))
                    self.assertNotIn("queued_plans", text)
        self.assertEqual(self.ask(self.coordinator, {"include_coordinator_state": "yes"})[:2], (True, True))
        self.assertNotIn("coordinator_state", json.loads(self.ask(self.coordinator, {})[2]))

    def test_the_state_carries_its_age_and_survives_the_byte_ceiling(self):
        self.write()
        offered, failed, text = self.ask(self.coordinator)
        self.assertEqual((offered, failed), (True, False), text)
        self.assertLessEqual(len(text.encode()), 12000)
        result = json.loads(text)
        state = result["coordinator_state"]
        self.assertGreater(result["omitted_chats"], 0)
        self.assertIs(state["untrusted_data"], True)
        self.assertIs(state["available"], True)
        self.assertTrue(55 <= state["age_seconds"] <= 120, state)
        # A file of an older build has no time of the last change.
        self.assertNotIn("content_changed_at", state)
        self.assertEqual(state["content_age_seconds"], state["age_seconds"])
        self.assertEqual(state["queued_plans"], {"items": [{"id": "0f0e0d0c-1111-4222-8333-444455556666", "title": "Plan",
                                                            "after": "plan:0F0E0D0C-1111-4222-8333-444455556667"}], "more": "+ 2 more"})

    def test_the_content_has_an_age_of_its_own(self):
        changed = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 600))
        self.write(content_changed_at=changed)
        state = json.loads(self.ask(self.coordinator)[2])["coordinator_state"]
        self.assertEqual(state["content_changed_at"], changed)
        self.assertTrue(595 <= state["content_age_seconds"] <= 660, state)
        self.assertTrue(55 <= state["age_seconds"] <= 120, state)

    def test_version_2_brings_the_assistant(self):
        summary = '<assistant-summary-0123456789ab untrusted-data="true">\nstate=completed\n</assistant-summary-0123456789ab>'
        self.write(version=2, autonomy={"assistant_mode": "shadow"}, assistant_summary=summary)
        state = json.loads(self.ask(self.coordinator)[2])["coordinator_state"]
        self.assertEqual((state["version"], state["autonomy"]["assistant_mode"], state["assistant_summary"]), (2, "shadow", summary))

    def test_a_missing_file_is_no_error_and_an_unknown_or_linked_one_is(self):
        self.assertEqual(json.loads(self.ask(self.coordinator)[2])["coordinator_state"], {"available": False, "untrusted_data": True})
        for version in (0, 3, None):
            self.write(version=version)
            self.assertTrue(self.ask(self.coordinator)[1], version)
        self.state.write_text("{", encoding="utf-8")
        self.assertTrue(self.ask(self.coordinator)[1])
        self.write()
        target = self.root.parent / "elsewhere.json"
        self.state.rename(target)
        self.state.symlink_to(target)
        _, failed, text = self.ask(self.coordinator)
        self.assertTrue(failed)
        self.assertNotIn("queued_plans", text)


class MessageOriginTests(unittest.TestCase):
    """Who wrote a user message, in every tool that returns message texts."""

    CID, SID = CoordinatorContextTests.CID, CoordinatorContextTests.SID
    setUp, call, chat, inspect = (CoordinatorContextTests.setUp, CoordinatorContextTests.call, CoordinatorContextTests.chat,
                                  CoordinatorContextTests.inspect)
    NOTE = "\n\n[Switchboard: message from the Overview coordinator. The user did not write it.]"
    JOB = "\n\n[Switchboard: chat job. The user set a done-when criterion.]"

    @staticmethod
    def record(text, turn=None, local="local"):
        return {"localID": local, "textSHA256": hashlib.sha256(text.encode("utf-8")).hexdigest(), "sentAt": 0,
                **({"turnID": turn} if turn else {})}

    def origins(self, args):
        """(text's first line, origin) of the chat's messages in inspect_chat; no helper key may leak."""
        events = self.inspect({}, args)[0]["transcript_events"]
        self.assertFalse([event for event in events if "_text" in event])
        return [(event["text"].split("\n")[0], event.get("origin")) for event in events]

    def test_the_note_prefixes_match_the_swift_contract(self):
        chats = load_module("_test_chats_origin", RUNTIME_DIR / "chats.py")
        source = (ROOT / "Sources/AgentContract/AgentValues.swift").read_text(encoding="utf-8")
        prefixes = [item for line in re.findall(r"static let prefixes = \[(.*)\]\n", source) for item in json.loads("[" + line + "]")]
        self.assertEqual(list(chats.NOTE_PREFIXES), prefixes)

    def test_index_tools_name_the_origin_and_read_an_older_index(self):
        row = ("c0", "p1", "p", "/p", "Alpha", "Claude", 1, 1700000300.0, "", 1700000300.0, 1700000000.0, 3, "ship")
        messages = [("c0", 0, "user", 1700000000.0, "ship it", "coordinator"), ("c0", 1, "user", 1700000001.0, "ship that", None),
                    ("c0", 2, "user", 1700000002.0, "ship event", "later")]
        snapshot = self.root / "chat-directory.json"
        snapshot.write_text(json.dumps({"generatedAt": "2026-12-19T10:00:00Z", "chats": [
            {"id": "live", "title": "L", "messages": [{"role": "user", "text": "a", "origin": "coordinator"}, {"role": "user", "text": "b"}]}]}), encoding="utf-8")
        for origin, expected in ((True, ["coordinator", None, "system"]), (False, [None, None, None])):
            with self.subTest(origin_column=origin):
                index = self.root / f"index-{origin}.sqlite"
                create_chat_index_db(index, [row], messages if origin else [item[:5] for item in messages], origin=origin)
                args = ["--snapshot", str(snapshot), "--index", str(index), "--chat", "own"]
                for name in ("read_chat", "read_messages"):
                    found = self.call(name, {"chat_id": "c0"}, args)[0]["messages"]
                    self.assertEqual([item["text"] for item in found], ["ship it", "ship that", "ship event"])
                    self.assertEqual([item.get("origin") for item in found], expected)
                    self.assertEqual(["origin" in item for item in found], [value is not None for value in expected])
                snippets = self.call("search_chats", {"query": "ship"}, args)[0]["chats"][0]["snippets"]
                self.assertEqual(len(snippets), 2)
                for item in snippets:
                    self.assertEqual(item.get("origin"), expected[item["position"]])
        live = self.call("read_chat", {"chat_id": "live"}, args)[0]["messages"]
        self.assertEqual([item.get("origin") for item in live], ["coordinator", None])

    def test_native_transcripts_name_the_origin_from_the_note(self):
        when = "2026-12-10T10:00:00Z"
        texts = ["Go" + self.NOTE, "Go" + self.NOTE + self.JOB, "Go", "[Switchboard: coordinator digest 1]", "Quote" + self.NOTE + " end"]
        shapes = {
            "claude-code": lambda text: {"type": "user", "timestamp": when, "message": {"content": [{"type": "text", "text": text}]}},
            "codex": lambda text: {"type": "response_item", "timestamp": when, "payload": {
                "type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}},
            "antigravity": lambda text: {"type": "USER_INPUT", "created_at": when, "content": f"<USER_REQUEST>\n{text}\n</USER_REQUEST>"},
        }
        base = self.root
        for agent, shape in shapes.items():
            with self.subTest(agent=agent):
                self.root = base / agent
                self.root.mkdir()
                self.assertEqual([origin for _, origin in self.origins(self.chat([shape(text) for text in texts], agent=agent))],
                                 ["coordinator", "coordinator", None, "system", None])

    def test_native_transcripts_match_the_sent_records(self):
        def turn(name):
            return {"type": "turn_context", "payload": {"turn_id": name}}

        def said(text):
            return {"type": "response_item", "timestamp": "2026-12-10T10:00:00Z",
                    "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}}
        # Injected context shares the turn; the same words in another turn are the user's own.
        lines = [turn("t1"), said("Go"), turn("t2"), said("<environment_context>"), said("Go" + self.JOB), turn("t3"), said("No turn")]
        sent = [self.record("Go", "t2", "a"), self.record("No turn", local="b")]
        self.assertEqual(self.origins(self.chat(lines, agent="codex", state={"coordinatorSent:" + self.CID: sent})),
                         [("Go", None), ("<environment_context>", None), ("Go", "coordinator"), ("No turn", "coordinator")])

    def test_a_sent_record_stands_for_one_message(self):
        lines = [{"type": "user", "timestamp": "2026-12-10T10:00:00Z", "message": {"content": text}} for text in ("Go", "Go" + self.NOTE, "Go")]
        self.assertEqual([origin for _, origin in self.origins(self.chat(lines, state={"coordinatorSent:" + self.CID: [self.record("Go", "t1")]}))],
                         [None, "coordinator", None])

    def test_the_saved_snapshot_names_the_origin(self):
        def item(name, text, kind="user", **presentation):
            return {"id": name, "kind": kind, "text": text, "presentation": {"kind": kind, **presentation}}
        items = [item("a", "Stored", origin="coordinator"), item("b", "By turn", turnID="t1"), item("c", "By ID"), item("d", "Mine", turnID="t2"),
                 item("e", "Mine", origin="user"), item("f", "Event", origin="later"), item("g", "Answer", kind="assistant")]
        sent = [self.record("By turn", "t1", "x"), self.record("By ID", "t9", "c"), self.record("Mine", "t8", "y")]
        args = self.chat([], state={"transcript:" + self.CID: {"items": items}, "coordinatorSent:" + self.CID: sent})
        next(self.root.glob("claude/projects/*/*.jsonl")).unlink()
        self.assertEqual(self.origins(args), [("Stored", "coordinator"), ("By turn", "coordinator"), ("By ID", "coordinator"), ("Mine", None),
                                              ("Mine", "user"), ("Event", "system"), ("Answer", None)])


class ProjectIdentifierTests(unittest.TestCase):
    MAIN, WIKI, TWIN_A, TWIN_B, GONE = (str(uuid.UUID(int=n)).upper() for n in range(1, 6))

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        folders = {self.MAIN: ("switchboard", "workspace-repo"), self.WIKI: ("super-wiki", "super-wiki"),
                   self.TWIN_A: ("Client A", "a/web"), self.TWIN_B: ("Client B", "b/web"), self.GONE: ("gone", "c/workspace-repo")}
        self.projects = []
        for pid, (name, folder) in folders.items():
            (self.root / folder).mkdir(parents=True)
            self.projects.append({"id": pid, "name": name, "path": str(self.root / folder), "removed": pid == self.GONE})
        (self.root / "link").symlink_to(self.root / "workspace-repo")
        create_metadata_db(self.root / "metadata.sqlite", {
            "projects": self.projects, "chats": [{"id": "own", "projectID": self.WIKI}]})
        self.plans, self.inbox = self.root / "plans", self.root / "inbox"
        for folder in (self.plans, self.inbox):
            folder.mkdir(mode=0o700)
        self.handoff_args = ["--root", str(self.root), "--chat", "own", "--handoff-inbox", str(self.inbox), "--handoff-plans", str(self.plans)]
        self.identifiers = ("switchboard", "SwitchBoard", "Workspace-Repo", self.MAIN.lower(),
                            str(self.root / "workspace-repo") + "/", str(self.root / "link"))

    def call(self, args, *calls):
        replies, _ = run_mcp(RUNTIME_DIR / "server.py", args, [
            {"jsonrpc": "2.0", "id": i, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
            for i, (name, arguments) in enumerate(calls)])
        results = [replies[i]["result"] for i in range(len(calls))]
        return [r["content"][0]["text"] if r.get("isError") else json.loads(r["content"][0]["text"]) for r in results]

    def plan(self, projects, **arguments):
        created, = self.call(self.handoff_args, ("create_handoff_plan", {
            "title": "P", "steps": [{"project": p, "title": "S", "prompt": "Do"} for p in projects], **arguments}))
        self.assertIsInstance(created, dict, created)
        return json.loads((self.plans / (created["plan_id"] + ".json")).read_text(encoding="utf-8"))

    def test_find_project_matches_every_identifier_and_fails_closed(self):
        common = load_module("common_ids", RUNTIME_DIR / "_common.py")
        for query in (*self.identifiers, "witchb"):
            with self.subTest(query=query):
                self.assertEqual(common.find_project(self.projects, query)["id"], self.MAIN)
        for query, error in (("web", "Ambiguous"), ("client", "Ambiguous"), (str(self.root / "missing"), "Unknown"), ("gone", "Unknown")):
            with self.subTest(query=query), self.assertRaisesRegex(ValueError, error):
                common.find_project(self.projects, query)

    def test_handoff_tools_accept_identifiers_and_keep_list_projects_schema(self):
        listed, ambiguous, partial, prepared = self.call(
            self.handoff_args, ("list_projects", {}), ("prepare_handoff", {"project": "web", "title": "T", "prompt": "P"}),
            ("prepare_handoff", {"project": "switch", "title": "T", "prompt": "P"}),
            ("prepare_handoff", {"project": "workspace-repo", "title": "T", "prompt": "P"}))
        self.assertEqual([set(p) for p in listed["projects"]], [{"id", "name"}] * 4)
        self.assertIn("ambiguous", ambiguous)
        self.assertIn("Unknown project", partial)
        self.assertIsInstance(prepared, dict)
        steps = self.plan(self.identifiers)["steps"]
        self.assertEqual({(s["targetProjectID"], s["targetProjectName"]) for s in steps}, {(self.MAIN, "switchboard")})

    def test_plan_document_project_follows_the_file(self):
        def owner(projects, path="docs/spec.md"):
            plan = self.plan(projects, document_path=path)
            return plan["documentProjectID"], plan["documentProjectName"]
        both = ["switchboard", "Client A"]
        self.assertEqual(owner(both), (self.WIKI, "super-wiki"))
        (self.root / "outside.md").write_text("x", encoding="utf-8")
        (self.root / "workspace-repo/escape.md").symlink_to(self.root / "outside.md")
        self.assertEqual(owner(["switchboard"], "escape.md"), (self.WIKI, "super-wiki"))
        for folder, expected in (("workspace-repo", (self.MAIN, "switchboard")), ("a/web", (self.WIKI, "super-wiki"))):
            (self.root / folder / "docs").mkdir()
            (self.root / folder / "docs/spec.md").write_text("x", encoding="utf-8")
            self.assertEqual(owner(both), expected)
        self.assertEqual(owner(["switchboard", "switchboard"]), (self.MAIN, "switchboard"))
        (self.root / "super-wiki/docs").mkdir()
        (self.root / "super-wiki/docs/spec.md").write_text("x", encoding="utf-8")
        self.assertEqual(owner(["switchboard"]), (self.WIKI, "super-wiki"))

    def test_complete_handoff_step_summary_limit_is_4_kib_of_utf8(self):
        plan = self.plan(["switchboard"])
        ref = {"planID": plan["id"], "stepID": plan["steps"][0]["id"]}
        for path in self.root.glob("metadata.sqlite*"):
            path.unlink()
        create_metadata_db(self.root / "metadata.sqlite", {
            "projects": self.projects, "chats": [{"id": "own", "projectID": self.MAIN, "handoffPlanRef": ref}]})
        too_long, done = self.call(self.handoff_args, ("complete_handoff_step", {"summary": "я" * 2049}),
                                   ("complete_handoff_step", {"summary": "я" * 1500}))
        self.assertIn("summary", too_long)
        self.assertTrue(done["completed"])
        stored = json.loads((self.plans / (plan["id"] + ".json")).read_text(encoding="utf-8"))
        self.assertEqual(stored["steps"][0]["summary"], "я" * 1500)

    def test_complete_handoff_step_saves_the_files_of_the_commit(self):
        repo = self.root / "workspace-repo"
        git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t"]
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "base"], check=True)
        (repo / "Файл 0.txt").write_text("x", encoding="utf-8")
        for index in range(40):
            (repo / f"f{index:02}.txt").write_text("x", encoding="utf-8")
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-q", "-m", "files"], check=True)
        for sha, expected in (("HEAD", [f"f{index:02}.txt" for index in range(30)]), ("deadbeef", [])):
            with self.subTest(sha=sha):
                plan = self.plan(["switchboard"])
                for path in self.root.glob("metadata.sqlite*"):
                    path.unlink()
                create_metadata_db(self.root / "metadata.sqlite", {"projects": self.projects, "chats": [
                    {"id": "own", "projectID": self.MAIN, "handoffPlanRef": {"planID": plan["id"], "stepID": plan["steps"][0]["id"]}}]})
                done, again = self.call(self.handoff_args, *[("complete_handoff_step", {"summary": "Done", "commit_sha": sha})] * 2)
                self.assertEqual(done["changed_files"], expected)
                self.assertEqual(again["changed_files"], expected)
                stored = json.loads((self.plans / (plan["id"] + ".json")).read_text(encoding="utf-8"))
                self.assertEqual(stored["steps"][0].get("changedFiles", []), expected)

    def test_chat_filters_accept_identifiers_and_still_match_text(self):
        chats = [("c1", self.MAIN, "switchboard", "/work/workspace-repo"), ("c2", self.WIKI, "super-wiki", "/work/super-wiki")]
        create_chat_index_db(self.root / "chat-index.sqlite", [
            (cid, pid, name, path, cid, "Claude", 0, 1700000000.0, "", 1700000000.0, 1700000000.0, 1, "req") for cid, pid, name, path in chats],
            [(cid, 0, "user", 1700000000.0, "hello") for cid, *_ in chats])
        snap = self.root / "chat-directory.json"
        snap.write_text(json.dumps({"generatedAt": "2026-12-19T10:00:00Z", "chats": [
            {"id": cid, "title": cid, "project": name, "state": "unread", "updated": "2026-12-19T10:00:00Z"} for cid, _, name, _ in chats]}), encoding="utf-8")
        args = ["--root", str(self.root), "--chat", "own", "--snapshot", str(snap), "--index", str(self.root / "chat-index.sqlite")]
        for query, expected in [(q, "c1") for q in (*self.identifiers, "witchb")] + [("wiki", "c2")]:
            with self.subTest(query=query):
                listed, found = self.call(args, ("list_chats", {"project": query}), ("search_chats", {"project": query}))
                self.assertEqual([c["id"] for c in listed["chats"]], [expected])
                self.assertEqual([c["chat_id"] for c in found["chats"]], [expected])

    def test_backlog_project_resolves_identifiers_and_unregistered_sections(self):
        hub = self.root / "super-wiki"
        (hub / "BACKLOG.md").write_text("### switchboard\n- [ ] **Main task**\n\n### wiki\n- [ ] **Wiki task**\n\n### web\n- [ ] **Web task**\n", encoding="utf-8")
        args = ["--root", str(self.root), "--chat", "own", "--backlog-project", str(hub), "--backlog-project-name", "super-wiki",
                "--backlog-hub", str(hub), "--backlog-allow-writes"]
        for query, section in [(q, "switchboard") for q in self.identifiers] + [("wiki", "wiki")]:
            with self.subTest(query=query):
                listed, = self.call(args, ("list_backlog", {"source": "hub", "project": query}))
                self.assertEqual(listed["hub"]["matched_sections"], [section])
        ambiguous, unknown, added, closed = self.call(
            args, ("list_backlog", {"source": "hub", "project": "web"}), ("add_backlog_item", {"title": "X", "source": "hub", "project": "/nowhere"}),
            ("add_backlog_item", {"title": "New", "source": "hub", "project": "workspace-repo"}),
            ("close_backlog_item", {"item": "Main task", "source": "hub", "project": self.MAIN}))
        self.assertIn("Ambiguous", ambiguous)
        self.assertIn("Unknown", unknown)
        self.assertEqual((added["section"], closed["section"]), ("switchboard", "switchboard"))
        text = (hub / "BACKLOG.md").read_text(encoding="utf-8")
        self.assertLess(text.index("**New**"), text.index("### wiki"))
        self.assertIn("- [x] **Main task**", text)
        self.assertNotIn("workspace-repo", text)


if __name__ == "__main__":
    unittest.main()
