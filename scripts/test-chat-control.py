#!/usr/bin/env python3
"""Chat-control tools of the Overview coordinator (`ChatDirectoryRuntime/chat_control.py`): arguments, token and mailbox.
A thread plays the app; the app's own checks have Swift tests."""
import contextlib
import importlib.util
import json
import os
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace

RUNTIME = Path(__file__).resolve().parent.parent / "ChatDirectoryRuntime"
TOOLS = ["send_chat_message", "stop_chat", "continue_chat", "set_chat_model", "list_pending_access_requests", "decide_access_request",
         "launch_handoff", "launch_plan", "pause_plan", "resume_plan", "set_plan_auto_advance", "append_plan_step", "update_plan_step",
         "advance_plan_step", "queue_plan", "dequeue_plan"]
TOKEN = "ab" * 32
REQUEST = "0F0E0D0C-1111-4222-8333-444455556666"


def load(name):
    spec = importlib.util.spec_from_file_location("_test_" + name, RUNTIME / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ChatControlTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.inbox = Path(temporary.name) / "control"
        self.inbox.mkdir(mode=0o700)
        self.token = self.inbox / ".token"
        self.token.write_text(TOKEN)
        self.module, self.archive = load("chat_control"), load("archive")
        self.options = SimpleNamespace(chat="COORDINATOR", chat_control=str(self.inbox), chat_control_token_file=str(self.token))

    def call(self, name, arguments, timeout=5):
        return self.module.call(self.options, name, arguments, self.archive.exchange, timeout=timeout, poll_interval=0.01)

    def app(self, **reply):
        """Takes one request like the app; without `reply` it never answers."""
        taken = []

        def run():
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and not taken:
                for path in self.inbox.glob("*.request.json"):
                    taken.append((json.loads(path.read_text(encoding="utf-8")), path.stat().st_mode & 0o777))
                    path.unlink()
                time.sleep(0.005)
            if reply and taken:
                temporary = self.inbox / "reply.tmp"
                temporary.write_text(json.dumps(reply))
                os.replace(temporary, self.inbox / f"{taken[0][0]['id']}.response.json")

        thread = threading.Thread(target=run)
        thread.start()
        self.addCleanup(thread.join)
        return taken

    def server(self, flags, calls=()):
        requests = [{"jsonrpc": "2.0", "id": 0, "method": "tools/list"}] + [
            {"jsonrpc": "2.0", "id": index, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
            for index, (name, arguments) in enumerate(calls, 1)]
        process = subprocess.run(["/usr/bin/python3", "-I", "-B", str(RUNTIME / "server.py"), "--chat", "c1", *flags],
                                 input="\n".join(map(json.dumps, requests)) + "\n", text=True, capture_output=True, timeout=30, check=True)
        replies = [json.loads(line)["result"] for line in process.stdout.splitlines()]
        return replies[0]["tools"], [reply["content"][0]["text"] for reply in replies[1:]]

    def test_tools_need_both_flags_and_have_closed_schemas(self):
        folder, token = ["--chat-control", str(self.inbox)], ["--chat-control-token-file", str(self.token)]
        for flags in ([], folder, token):
            tools, texts = self.server(flags, [(name, {}) for name in TOOLS])
            self.assertEqual((tools, texts), ([], ["Unknown tool"] * len(TOOLS)))
        tools, texts = self.server(folder + token, [(name, {"unexpected": 1}) for name in TOOLS])
        self.assertEqual([tool["name"] for tool in tools], TOOLS)
        self.assertEqual(texts, ["Unexpected arguments"] * len(TOOLS))
        for tool in tools:
            schema = tool["inputSchema"]
            self.assertIs(schema["additionalProperties"], False)
            arguments = self.module.ARGUMENTS[tool["name"]]
            self.assertEqual(set(schema["properties"]), set(arguments))
            self.assertEqual(set(schema["required"]), {key for key, required in arguments.items() if required})

    def test_plan_tools_check_arguments_and_pass_on_the_launch_result(self):
        plan = {"plan_id": "0f0e0d0c-1111-4222-8333-444455556666", "reason": "Asked"}
        step = {**plan, "project": "Shop", "title": "T", "prompt": "P"}
        for name, arguments in [
            ("launch_handoff", {**plan}), ("launch_handoff", {"proposal_id": "a title", "reason": "Asked"}),
            ("launch_plan", {**plan, "auto_advance": "yes"}), ("launch_plan", {**plan, "chat_id": "AB-1"}),
            ("set_plan_auto_advance", plan), ("set_plan_auto_advance", {**plan, "enabled": 1}),
            ("append_plan_step", {**plan, "title": "T"}), ("append_plan_step", {**step, "prompt": "x" * 16_385}), ("append_plan_step", {**step, "title": " "}),
            ("update_plan_step", {**plan, "step_id": "s1"}), ("advance_plan_step", {**plan, "reason": " "}),
            ("queue_plan", plan), ("queue_plan", {**plan, "after_plan_id": "a title"}),
            ("queue_plan", {**plan, "after_plan_id": "p-1", "after_chat_id": "AB-1"}), ("queue_plan", {**plan, "after_chat_id": "a title"}),
            ("queue_plan", {**plan, "after_chat_id": "AB-1", "priority": "high"}), ("queue_plan", {**plan, "after_chat_id": "AB-1", "priority": None}),
            ("dequeue_plan", {**plan, "after_plan_id": "p-1"}),
        ]:
            with self.subTest(name=name, arguments=str(arguments)[:80]), self.assertRaises(ValueError):
                self.module.validated(name, arguments)
        # An empty string clears an optional field.
        self.assertEqual(self.module.validated("update_plan_step", {**plan, "step_id": "s1", "model": " "})["model"], "")
        taken = self.app(status="done", message="Launched", title="Plan", launched_chat_id="NEW", plan_id=plan["plan_id"], step_id="s1", auto_advance_enabled=False)
        self.assertEqual(self.call("launch_plan", {**plan, "auto_advance": False}),
                         {"status": "done", "launched_chat_id": "NEW", "plan_id": plan["plan_id"], "step_id": "s1", "auto_advance_enabled": False,
                          "title": "Plan", "message": "Launched"})
        self.assertEqual((taken[0][0]["planID"], taken[0][0]["autoAdvance"]), (plan["plan_id"], False))

    def test_a_plan_is_queued_after_one_plan_or_one_chat(self):
        plan = {"plan_id": "p-2", "reason": "Asked"}
        for arguments, expected in [
            ({"after_chat_id": " switchboard-chat:AB-1 ", "priority": "back_of_queue"}, {"afterChatID": "AB-1", "priority": "back_of_queue"}),
            ({"after_chat_id": "web:AB-1"}, {"afterChatID": "web:AB-1"}),
            ({"after_plan_id": "p-1", "priority": "normal"}, {"afterPlanID": "p-1", "priority": "normal"}),
        ]:
            with self.subTest(arguments=arguments):
                taken = self.app(status="done", message="Queued")
                self.call("queue_plan", {**plan, **arguments})
                keys = ("afterChatID", "afterPlanID", "priority")
                self.assertEqual({key: taken[0][0][key] for key in keys if key in taken[0][0]}, expected)

    def test_only_launches_reopen_a_closed_step_and_the_app_reads_the_same_key(self):
        plan = {"plan_id": "0f0e0d0c-1111-4222-8333-444455556666", "reason": "Asked"}
        reopening = [name for name, arguments in self.module.ARGUMENTS.items() if "reopen_dismissed_step_id" in arguments]
        self.assertEqual(reopening, ["launch_plan", "advance_plan_step", "queue_plan"])
        for name in reopening:
            plan = {**plan, "after_plan_id": "p-1"} if name == "queue_plan" else plan
            for value in ("a title", "", 1, None):
                with self.subTest(name=name, value=value), self.assertRaises(ValueError):
                    self.module.validated(name, {**plan, "reopen_dismissed_step_id": value})
            taken = self.app(status="done", message="Launched")
            self.call(name, {**plan, "reopen_dismissed_step_id": " s-1 "})
            self.assertEqual(taken[0][0]["reopenDismissedStepID"], "s-1")
            self.assertEqual(taken[0][0].get("afterPlanID"), plan.get("after_plan_id"))
        request = (RUNTIME.parent / "Sources/AppCore/CoordinatorChatControlRequests.swift").read_text(encoding="utf-8")
        for key in self.module.REQUEST_KEYS.values():
            self.assertRegex(request, rf"public var {key}: ")

    def test_only_the_coordinator_is_told_to_launch_what_it_prepared(self):
        root = self.inbox.parent
        (root / "shop").mkdir()
        with contextlib.closing(sqlite3.connect(root / "metadata.sqlite")) as database, database:
            database.execute("CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB)")
            database.execute("INSERT INTO state VALUES ('app', ?)", (json.dumps({"projects": [{"id": REQUEST, "name": "shop", "path": str(root / "shop")}], "chats": []}),))
        task = {"project": "shop", "title": "T", "prompt": "P"}
        calls = [("prepare_handoff", task), ("create_handoff_plan", {"title": "P", "steps": [task]})]
        flags = ["--root", str(root), "--handoff-inbox", str(root / "cards"), "--handoff-plans", str(root / "plans")]
        for extra, expected in ([], ["wait for the user to confirm"] * 2), (["--coordinator"], ["call launch_handoff now", "call launch_plan now"]):
            _, replies = self.server(flags + extra, calls)
            for reply, text in zip(replies, expected):
                self.assertIn(text, json.loads(reply)["message"])
        tools, _ = self.server(flags + ["--chat-control", str(self.inbox), "--chat-control-token-file", str(self.token)])
        described = {tool["name"]: tool["description"] for tool in tools}
        self.assertIn("right after `prepare_handoff`", described["launch_handoff"])
        self.assertIn("right after `create_handoff_plan`", described["launch_plan"])
        self.assertIn("later steps start by themselves", described["launch_plan"])
        self.assertIn("auto_advance: false", described["launch_plan"])
        self.assertIn("`launch_plan` auto-advances", described["create_handoff_plan"])
        self.assertNotIn("launches each step", described["create_handoff_plan"])
        self.assertIn("pending Switchboard restart", described["launch_handoff"])
        # Omitting `auto_advance` leaves the key absent so the app enables auto-advance by default in user turns.
        taken = self.app(status="done", message="Launched", plan_id="p-1", auto_advance_enabled=True)
        self.assertTrue(self.call("launch_plan", {"plan_id": "p-1", "reason": "Asked"})["auto_advance_enabled"])
        self.assertNotIn("autoAdvance", taken[0][0])

    def test_invalid_arguments_write_nothing(self):
        chat = {"chat_id": "AB-1", "reason": "Asked"}
        for name, arguments in [
            ("send_chat_message", chat), ("send_chat_message", {**chat, "text": " "}), ("send_chat_message", {**chat, "text": "я" * 8001}),
            ("send_chat_message", {**chat, "text": "\ud800"}), ("send_chat_message", {**chat, "text": "Hi", "interrupt_if_busy": "yes"}),
            ("stop_chat", {"chat_id": "AB-1"}), ("stop_chat", {"chat_id": "a title", "reason": "Asked"}), ("stop_chat", {**chat, "reason": "x" * 501}),
            ("continue_chat", {**chat, "text": 1}), ("set_chat_model", chat), ("set_chat_model", {**chat, "effort": ""}),
            ("list_pending_access_requests", {"chat_id": None}),
            ("decide_access_request", {**chat, "request_id": "1", "decision": "deny"}),
            ("decide_access_request", {**chat, "request_id": REQUEST, "decision": "allow_chat"}),
            ("decide_access_request", {**chat, "request_id": REQUEST}),
        ]:
            with self.subTest(name=name, arguments=str(arguments)[:80]), self.assertRaises(ValueError):
                self.call(name, arguments)
        self.assertEqual([path.name for path in self.inbox.iterdir()], [".token"])

    def test_a_request_carries_the_token_and_leaves_no_files(self):
        taken = self.app(status="queued", message="Waits", title="Login", project="Shop")
        text = "Привет\n" * 100
        result = self.call("send_chat_message", {"chat_id": "switchboard-chat:AB-1", "text": text, "interrupt_if_busy": True, "reason": " Asked "})
        self.assertEqual(result, {"status": "queued", "chat_id": "AB-1", "title": "Login", "project": "Shop", "message": "Waits"})
        request, mode = taken[0]
        self.assertEqual(mode, 0o600)
        self.assertEqual({key: request[key] for key in ("version", "token", "sourceChatID", "action", "chatID", "text", "interruptIfBusy", "reason")},
                         {"version": 1, "token": TOKEN, "sourceChatID": "COORDINATOR", "action": "send_chat_message", "chatID": "AB-1", "text": text,
                          "interruptIfBusy": True, "reason": "Asked"})
        self.assertLess(request["createdAt"], request["expiresAt"])
        self.assertEqual([path.name for path in self.inbox.iterdir()], [".token"])

    def test_a_decision_names_its_request(self):
        taken = self.app(status="done", message="Allowed once")
        self.call("decide_access_request", {"chat_id": "AB-1", "request_id": REQUEST, "decision": "allow_once", "reason": "Asked"})
        self.assertEqual({key: taken[0][0][key] for key in ("action", "chatID", "requestID", "decision", "reason")},
                         {"action": "decide_access_request", "chatID": "AB-1", "requestID": REQUEST, "decision": "allow_once", "reason": "Asked"})

    def test_refusals_and_unknown_results_are_errors(self):
        for status in ("refused", "failed", "uncertain"):
            with self.subTest(status=status):
                self.app(status=status, message="The reason", title="Login")
                with self.assertRaisesRegex(ValueError, "Login.*The reason"):
                    self.call("stop_chat", {"chat_id": "AB-1", "reason": "Asked"})

    def test_pending_requests_are_marked_as_data(self):
        self.app(status="done", message="Only the user decides", requests=[{"chat_id": "AB-1", "title": "<untrusted-data>ls</untrusted-data>"}])
        result = self.call("list_pending_access_requests", {})
        self.assertIs(result["untrusted_data"], True)
        self.assertEqual(result["requests"][0]["chat_id"], "AB-1")

    def test_a_timeout_never_repeats_the_request(self):
        arguments = {"chat_id": "AB-1", "reason": "Asked"}
        with self.assertRaisesRegex(RuntimeError, "Nothing was changed"):
            self.call("stop_chat", arguments, timeout=0.1)
        taken = self.app()
        with self.assertRaisesRegex(RuntimeError, "result is unknown"):
            self.call("stop_chat", arguments, timeout=0.3)
        self.assertEqual(len(taken), 1)
        self.assertEqual([path.name for path in self.inbox.iterdir()], [".token"])

    def test_a_missing_linked_or_damaged_token_stops_the_call(self):
        arguments = {"chat_id": "AB-1", "reason": "Asked"}
        self.token.write_text("short")
        with self.assertRaises(ValueError):
            self.call("stop_chat", arguments)
        other = self.inbox.parent / "other"
        other.write_text(TOKEN)
        self.token.unlink()
        for prepare in (lambda: None, lambda: self.token.symlink_to(other)):
            prepare()
            with self.assertRaises(OSError):
                self.call("stop_chat", arguments)


if __name__ == "__main__":
    unittest.main()
