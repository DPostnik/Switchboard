#!/usr/bin/env python3
"""`get_account_limits` (`ChatDirectoryRuntime/limits.py`): gating, computed fields, sanitizing and the refresh mailbox.
A thread plays the app; the app's own part has Swift tests."""
import importlib.util
import json
import os
import re
import subprocess
import tempfile
import threading
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent.parent
RUNTIME = ROOT / "ChatDirectoryRuntime"

spec = importlib.util.spec_from_file_location("_test_limits", RUNTIME / "limits.py")
limits = importlib.util.module_from_spec(spec)
spec.loader.exec_module(limits)


def iso(offset):
    return datetime.fromtimestamp(time.time() + offset, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def connection(kind="claude", remaining=50, fetched=-60, **extra):
    return {"connection_id": "C-" + kind, "provider_kind": kind, "connected": True, "used_by_autonomy": True,
            "fetched_at": None if fetched is None else iso(fetched), "sticky_low": False, "sticky_low_windows": [],
            "ordinary_usage_allowed": True,
            "buckets": [{"id": "all", "name": "All", "windows": [
                {"id": "5h", "remaining_percent": remaining, "duration_minutes": 300, "resets_at": iso(3600)}]}], **extra}


def sticky(resets):
    return {"sticky_low": True, "sticky_low_windows": [
        {"bucket_id": "all", "bucket_name": "All", "window": "5h", "remaining_percent": 4, "resets_at": resets}]}


class AccountLimitsTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.inbox = self.root / "account-limits-refresh"
        self.ctx = SimpleNamespace(root=str(self.root), max_observation_bytes=None)

    def write(self, *connections, floor=10, version=1):
        (self.root / "account-limits.json").write_text(json.dumps(
            {"version": version, "generated_at": iso(0), "autonomy_quota_floor_percent": floor, "connections": list(connections)}))

    def call(self, timeout=5, **arguments):
        return limits.get_account_limits(self.ctx, arguments, timeout=timeout, poll_interval=0.01)

    def one(self, **fields):
        self.write(connection(**fields))
        return self.call()["connections"][0]

    def serve(self, arguments, *requests):
        lines = "\n".join(json.dumps({"jsonrpc": "2.0", "id": i, **request}) for i, request in enumerate(requests)) + "\n"
        run = subprocess.run(["/usr/bin/python3", "-I", "-B", str(RUNTIME / "server.py"), "--root", str(self.root), "--chat", "own", *arguments],
                             input=lines, text=True, capture_output=True, timeout=30, check=True)
        return [json.loads(line)["result"] for line in run.stdout.splitlines()]

    def app(self, status, before=lambda: None):
        """Answers one request like the app; the returned list gets the request and its file mode."""
        self.inbox.mkdir(mode=0o700)
        taken = []

        def run():
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and not taken:
                for path in self.inbox.glob("*.request.json"):
                    taken.append((json.loads(path.read_text()), path.stat().st_mode & 0o777))
                    path.unlink()
                time.sleep(0.005)
            if taken:
                before()
                temporary = self.inbox / "reply.tmp"
                temporary.write_text(json.dumps({"version": 1, "id": taken[0][0]["id"], "status": status}))
                os.replace(temporary, self.inbox / f"{taken[0][0]['id']}.response.json")

        thread = threading.Thread(target=run)
        thread.start()
        self.addCleanup(thread.join)
        return taken

    def test_only_app_state_without_references_offers_the_tool(self):
        self.write(connection())
        references = self.root / "refs.json"
        references.write_text('{"chats": []}')
        call = {"method": "tools/call", "params": {"name": "get_account_limits", "arguments": {}}}
        for arguments, offered in ([], False), (["--app-state"], True), (["--app-state", "--references", str(references)], False):
            listed, called = self.serve(arguments, {"method": "tools/list"}, call)
            tool = next((tool for tool in listed["tools"] if tool["name"] == "get_account_limits"), None)
            self.assertEqual(tool is not None, offered, arguments)
            self.assertEqual(bool(called.get("isError")), not offered, arguments)
            if tool:
                self.assertTrue(tool["annotations"]["readOnlyHint"])
                self.assertFalse(tool["inputSchema"]["additionalProperties"])
                self.assertEqual(json.loads(called["content"][0]["text"])["connections"][0]["provider_kind"], "claude")

    def test_age_and_staleness_are_computed_at_the_call(self):
        fresh, old, never, ahead = (self.one(fetched=value) for value in (-60, -1900, None, 300))
        self.assertTrue(58 <= fresh["age_seconds"] <= 65 and not fresh["stale"])
        self.assertTrue(old["age_seconds"] >= 1899 and old["stale"])
        self.assertTrue(never["age_seconds"] is None and never["stale"])
        self.assertTrue(ahead["age_seconds"] == 0 and not ahead["stale"])

    def test_below_autonomy_floor(self):
        cases = [
            (dict(remaining=10), False), (dict(remaining=9), True), (dict(remaining=None), False),
            (dict(remaining=80, ordinary_usage_allowed=False), True), (dict(remaining=80, ordinary_usage_allowed=None), False),
            # A low window counts only while the limits are old and its reset has not passed.
            (dict(remaining=80, **sticky(iso(600))), False), (dict(remaining=80, fetched=-3600, **sticky(iso(600))), True),
            (dict(remaining=80, fetched=None, **sticky(None)), True), (dict(remaining=80, fetched=-3600, **sticky(iso(-600))), False),
        ]
        for fields, expected in cases:
            self.assertIs(self.one(**fields)["below_autonomy_floor"], expected, fields)
        self.write(connection(remaining=15), floor=20)
        result = self.call()
        self.assertTrue(result["connections"][0]["below_autonomy_floor"] and result["autonomy_quota_floor_percent"] == 20)

    def test_agent_filter_and_arguments(self):
        self.write(connection("claude"), connection("codex"), connection("antigravity"))
        self.assertEqual(len(self.call()["connections"]), 3)
        self.assertEqual([item["provider_kind"] for item in self.call(agent="codex")["connections"]], ["codex"])
        for arguments in {"agent": "gemini"}, {"agent": ["codex"]}, {"refresh": 1}, {"refresh": "true"}, {"project": "x"}:
            with self.assertRaises(ValueError, msg=arguments):
                self.call(**arguments)

    def test_fields_the_app_does_not_name_never_leave_the_file(self):
        secret = {"email": "me@example.com", "accountLabel": "me@example.com", "account_id": "acct-1", "token": "sk-abcdefghijklmnopqrstuv"}
        item = connection(**secret)
        item["buckets"][0].update(secret)
        item["buckets"][0]["windows"][0].update(secret)
        self.write(item)
        result = self.call()
        self.assertNotRegex(json.dumps(result), r"example\.com|acct-1|sk-abc|accountLabel")
        self.assertIs(result["untrusted_data"], True)
        self.assertEqual((result["status"], result["refresh_status"]), ("ok", "not_requested"))

    def test_refresh_sends_one_owner_only_request_and_reads_the_new_file(self):
        self.write(connection("codex", remaining=5))
        taken = self.app("refreshed", before=lambda: self.write(connection("codex", remaining=90, fetched=0)))
        result = self.call(agent="codex", refresh=True)
        self.assertEqual(result["refresh_status"], "refreshed")
        self.assertEqual(result["connections"][0]["buckets"][0]["windows"][0]["remaining_percent"], 90)
        request, mode = taken[0]
        self.assertEqual((request["version"], request["agent"], mode), (1, "codex", 0o600))
        self.assertEqual(list(self.inbox.glob("*.json")), [])

    def test_throttled_refresh_returns_the_stored_limits(self):
        self.write(connection())
        taken = self.app("throttled")
        result = self.call(refresh=True)
        self.assertEqual((result["refresh_status"], len(result["connections"])), ("throttled", 1))
        self.assertNotIn("agent", taken[0][0])

    def test_refresh_without_an_answer_falls_back_and_leaves_no_request(self):
        self.write(connection())
        self.assertEqual(self.call(refresh=True)["refresh_status"], "timeout")  # no folder: the app never ran
        self.inbox.mkdir()
        started = time.monotonic()
        result = self.call(refresh=True, timeout=0.1)
        self.assertLess(time.monotonic() - started, 2)
        self.assertEqual((result["refresh_status"], len(result["connections"])), ("timeout", 1))
        self.assertEqual(list(self.inbox.iterdir()), [])

    def test_missing_damaged_and_newer_files(self):
        for refresh in False, True:
            result = self.call(refresh=refresh)
            self.assertEqual((result["status"], result["refresh_status"], result["connections"]), ("missing", "unavailable", []))
            self.assertEqual(result["autonomy_quota_floor_percent"], 10)
        for text in "{", "[]", '{"version": 2}':
            (self.root / "account-limits.json").write_text(text)
            with self.assertRaises(RuntimeError, msg=text):
                self.call()

    def test_the_byte_budget_holds(self):
        name = "Модель " * 20
        self.write(*(connection(f"agent{index}", buckets=[{"id": f"b{n}", "name": name, "windows": []} for n in range(8)]) for index in range(12)))
        result, = self.serve(["--app-state", "--max-observation-bytes", "9000"],
                             {"method": "tools/call", "params": {"name": "get_account_limits", "arguments": {}}})
        text = result["content"][0]["text"]
        self.assertLessEqual(len(text.encode()), 9000)
        self.assertGreaterEqual(len(json.loads(text)["connections"]), 1)

    def test_constants_match_the_app(self):
        source = (ROOT / "Sources/AppCore/CoordinatorAutomation.swift").read_text(encoding="utf-8")
        self.assertIn(f"minimumRemainingPercent = {limits.DEFAULT_FLOOR}\n", source)
        self.assertIn(f"maximumAge: TimeInterval = {limits.STALE_SECONDS}\n", source)
        snapshot = (ROOT / "Sources/AppCore/AccountLimitsSnapshot.swift").read_text(encoding="utf-8")
        for name in limits.SNAPSHOT_NAME, limits.REFRESH_FOLDER:
            self.assertIn(f'"{name}"', snapshot)
        body = snapshot.split("enum Status", 1)[1].split("}", 1)[0]
        cases = [raw or name for name, raw in re.findall(r'case (\w+)(?: = "(\w+)")?', body)]
        self.assertEqual(sorted(cases), sorted(limits.REFRESH_STATUSES))


if __name__ == "__main__":
    unittest.main()
