#!/usr/bin/env python3
"""Unit tests for modular ChatDirectoryRuntime (Phases 1-3): fail-soft loading, data_version cache,
zero bytecode, chat tool upgrades, UTF-8 observation budget, and --app-state read-only state tools.
"""
import importlib.util
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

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


def create_chat_index_db(path, chats, messages):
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
            "date UNINDEXED, text, tokenize='unicode61 remove_diacritics 2')"
        )
        conn.execute("INSERT INTO meta VALUES ('schema', '3')")
        for row in chats:
            conn.execute("INSERT INTO chats VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)", row)
        for row in messages:
            conn.execute("INSERT INTO messages VALUES (?,?,?,?,?)", row)
        conn.commit()
    finally:
        conn.close()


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


if __name__ == "__main__":
    unittest.main()
