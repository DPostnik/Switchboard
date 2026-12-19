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


if __name__ == "__main__":
    unittest.main()
