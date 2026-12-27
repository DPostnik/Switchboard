#!/usr/bin/env python3
"""Tool gates of ChatDirectoryRuntime for a scheduled run (diagnostics and the app's log, no other chat and no restart),
and the language and size of the full tool list."""
import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

SERVER = Path(__file__).resolve().parent.parent / "ChatDirectoryRuntime/server.py"
CROSS_CHAT = ["list_chats", "read_chat", "search_chats", "chat_outline", "read_messages", "inspect_chat"]

# Every tool with all flags on, and the compact UTF-8 JSON size of their `tools/list` (measured 2026-12-27).
TOOL_COUNT = 45
TOOL_LIST_BYTES = 34_100
# The coordinator alone also gets the card and plan tools.
COORDINATOR_PLAN_TOOLS = {"launch_handoff", "launch_plan", "pause_plan", "resume_plan", "set_plan_auto_advance", "append_plan_step",
                          "update_plan_step", "advance_plan_step", "queue_plan", "dequeue_plan"}
COORDINATOR_PLAN_TOOL_BYTES = 5_700


def exchange(arguments, requests):
    process = subprocess.run(["/usr/bin/python3", "-I", str(SERVER), *arguments], input="\n".join(map(json.dumps, requests)) + "\n",
                             text=True, capture_output=True, timeout=45, check=True)
    return {reply["id"]: reply["result"] for reply in map(json.loads, process.stdout.splitlines())}


def list_tools(arguments):
    return exchange(arguments, [{"jsonrpc": "2.0", "id": 0, "method": "tools/list"}])[0]["tools"]


def run_mcp(arguments, calls):
    requests = [{"jsonrpc": "2.0", "id": 0, "method": "tools/list"}]
    requests += [{"jsonrpc": "2.0", "id": index, "method": "tools/call", "params": {"name": name, "arguments": values}}
                 for index, (name, values) in enumerate(calls, 1)]
    replies = exchange(arguments, requests)
    return [tool["name"] for tool in replies[0]["tools"]], [replies[index] for index in range(1, len(calls) + 1)]


class ScheduledToolGateTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        project = Path(temporary.name) / "project"
        executable = project / "build/Switchboard.app/Contents/MacOS/Switchboard"
        executable.parent.mkdir(parents=True)
        os.close(os.open(executable, os.O_WRONLY | os.O_CREAT, 0o755))
        self.host = ["--chat", "own", "--diagnostics-project", str(project), "--host-app", str(executable),
                     "--log-subsystem", "local.daniil.switchboard"]

    def test_scheduled_run_has_only_diagnostics_and_the_log(self):
        refused = CROSS_CHAT + ["request_app_restart"]
        names, replies = run_mcp(self.host + ["--no-restart"], [(name, {}) for name in refused] + [
            ("project_diagnostics", {"operation": "load"}), ("app_log", {"minutes": 0}), ("app_log", {"minutes": 1, "limit": 1})])
        self.assertEqual(names, ["project_diagnostics", "app_log"])
        for name, reply in zip(refused, replies):
            self.assertTrue(reply.get("isError"), name)
            self.assertEqual(reply["content"][0]["text"], "Unknown tool", name)
        load, invalid, log = replies[len(refused):]
        self.assertFalse(load.get("isError"), load)
        self.assertIn("cores", json.loads(load["content"][0]["text"]))
        self.assertIn("minutes", invalid["content"][0]["text"])
        # `log show` cannot run inside a sandbox; the call must still reach the tool.
        self.assertNotEqual(log["content"][0]["text"], "Unknown tool")
        if not os.environ.get("SWITCHBOARD_EXTERNAL_SANDBOX"):
            self.assertFalse(log.get("isError"), log)

    def test_interactive_chat_keeps_the_restart(self):
        names, replies = run_mcp(self.host, [("request_app_restart", {"unexpected": 1})])
        self.assertEqual(names, ["project_diagnostics", "app_log", "request_app_restart"])
        self.assertIn("No arguments", replies[0]["content"][0]["text"])

    def test_no_restart_without_a_host_adds_nothing(self):
        names, replies = run_mcp(self.host[:4] + ["--no-restart"], [("app_log", {}), ("request_app_restart", {})])
        self.assertEqual(names, ["project_diagnostics"])
        self.assertEqual([reply["content"][0]["text"] for reply in replies], ["Unknown tool"] * 2)

    def test_full_tool_list_is_english_and_bounded(self):
        root = Path(self.host[3])
        flags = {"--snapshot": "snapshot.json", "--index": "index.sqlite", "--root": "", "--handoff-inbox": "inbox", "--handoff-plans": "plans",
                 "--cross-review-inbox": "cross-review", "--plan-review": "plan-review", "--backlog-project": "", "--schedule-control": "schedule",
                 "--coding-worker": "worker", "--chat-archive": "archive", "--chat-control": "control",
                 "--chat-control-token-file": "control/.token"}
        arguments = self.host + ["--app-state", "--backlog-allow-writes"] + [
            value for flag, name in flags.items() for value in (flag, str(root / name))]
        for language in ("en", "ru"):
            tools = list_tools(arguments + ["--language", language])
            text = json.dumps(tools, ensure_ascii=False, separators=(",", ":"))
            others = [tool for tool in tools if tool["name"] not in COORDINATOR_PLAN_TOOLS]
            self.assertEqual(len(tools), TOOL_COUNT)
            self.assertIsNone(re.search("[\u0400-\u04ff]", text), language)
            self.assertLessEqual(len(json.dumps(others, ensure_ascii=False, separators=(",", ":")).encode()), TOOL_LIST_BYTES, language)
            self.assertLessEqual(len(text.encode()), TOOL_LIST_BYTES + COORDINATOR_PLAN_TOOL_BYTES, language)


if __name__ == "__main__":
    unittest.main()
