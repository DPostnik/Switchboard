#!/usr/bin/env python3
"""Tool gates of ChatDirectoryRuntime for a scheduled run (diagnostics and the app's log, no other chat and no restart),
and the language and size of the full tool list."""
import json
import os
import re
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

SERVER = Path(__file__).resolve().parent.parent / "ChatDirectoryRuntime/server.py"
CROSS_CHAT = ["list_chats", "read_chat", "search_chats", "chat_outline", "read_messages", "inspect_chat"]

# Every tool with all flags on, and the compact UTF-8 JSON size of their `tools/list` (measured 2027-01-02, with `cold_offload`, `propose_settings_change`, and `assistant_decision_history`).
TOOL_COUNT = 52
TOOL_LIST_BYTES = 45_200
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

    def test_self_check_needs_an_interactive_chat_of_the_host_project(self):
        folder = Path(self.host[3]) / "self-check"
        flag = ["--autonomy-self-check", str(folder)]
        call = ("run_autonomy_self_check", {"action": "status", "wait_seconds": 0})
        for arguments in (self.host + ["--no-restart"] + flag, self.host + ["--coordinator"] + flag, self.host[:4] + flag, self.host,
                          self.host + ["--references", str(folder / "refs.json")] + flag):
            names, replies = run_mcp(arguments, [call])
            self.assertNotIn(call[0], names)
            self.assertEqual(replies[0]["content"][0]["text"], "Unknown tool")
        invalid = [{"scenario": "other"}, {"scenario": None}, {"command": "ls"}, {"action": "stop"}, {"action": "status", "scenario": "all"},
                   {"run_id": "12345678"}, {"action": "status", "run_id": "../latest"}, {"wait_seconds": 61}, {"wait_seconds": True}, {"wait_seconds": "5"}]
        names, replies = run_mcp(self.host + flag, [(call[0], values) for values in invalid] + [call])
        self.assertIn(call[0], names)
        for values, reply in zip(invalid, replies):
            self.assertTrue(reply.get("isError"), values)
        self.assertIn("No self-check has run yet", replies[-1]["content"][0]["text"])
        self.assertFalse(folder.exists(), "an invalid call left a request")

    def test_pool_no_restart_keeps_the_self_check(self):
        arguments = self.host + ["--pool-no-restart", "--autonomy-self-check", str(Path(self.host[3]) / "self-check")]
        names, replies = run_mcp(arguments, [("request_app_restart", {}), ("run_autonomy_self_check", {"action": "status", "wait_seconds": 0})])
        self.assertEqual(names, ["project_diagnostics", "app_log", "run_autonomy_self_check"])
        self.assertEqual(replies[0]["content"][0]["text"], "Unknown tool")
        self.assertIn("No self-check has run yet", replies[1]["content"][0]["text"])

    def test_propose_settings_change_gate_and_arguments(self):
        root = Path(self.host[3])
        folder, call = root / "settings-proposals", ("propose_settings_change", {"semantic_memory": True})
        state, flag = ["--chat", "own", "--root", str(root), "--app-state"], ["--settings-proposals-dir", str(folder)]
        for arguments in (state, state[:-1] + flag, state[2:] + flag, state[:3] + [str(root), "--app-state", "--references", str(root / "r.json")] + flag,
                          ["--chat", "../own"] + state[2:] + flag):
            names, replies = run_mcp(arguments, [call])
            self.assertNotIn(call[0], names)
            self.assertEqual(replies[0]["content"][0]["text"], "Unknown tool")
        project = {"project": "Demo"}
        invalid = [{}, {"reason": "why"}, {"chat": "other", "semantic_memory": True}, {"semantic_memory": 1}, {"semantic_memory": None},
                   {"semantic_memory": True, "reason": "x" * 301}, {"changes": []}, {"changes": [project]}, {"changes": [{"sandbox": True}]},
                   {"changes": [{**project, "add_presets": []}]}, {"changes": [{**project, "clear_coding_worker": False}]}, {"remove_backlog_hub": False},
                   {"changes": [{**project, "sandbox": True}] * 33}, {"changes": [{**project, "addPresets": ["swift"]}]},
                   {"changes": [{**project, "proxy_credentials": []}]}, {"changes": [{**project, "add_folders": [{"path": "/a"}]}]},
                   {"changes": [{**project, "add_commands": ["a\nb"]}]}, {"changes": [{**project, "autonomy_mode": "all"}]},
                   {"changes": [{**project, "chat_models": {"other": {"model": "m"}}}]}, {"autonomy_self_healing": "on"}, {"backlog_hub": {"backlog_file": "b"}},
                   {"changes": [{**project, "add_keychain_items": [{"service": "s"}] * 9}]}, {"coding_worker": {"max_turns": 5.5}},
                   {"changes": [{**project, "add_commands": ["x" * 1000] * 64}] * 2}, {"mail_account": "sk-secret"}, {"sk-secret": True}]
        names, replies = run_mcp(state + flag, [(call[0], values) for values in invalid])
        self.assertIn(call[0], names)
        for values, reply in zip(invalid, replies):
            self.assertTrue(reply.get("isError"), str(values)[:200])
            self.assertNotIn("sk-secret", reply["content"][0]["text"])
        self.assertFalse(folder.exists(), "an invalid call left a request")
        target = root / "elsewhere"
        target.mkdir()
        folder.symlink_to(target)
        _, replies = run_mcp(state + flag, [call])
        self.assertTrue(replies[0].get("isError"))
        self.assertEqual(list(target.iterdir()), [])

    def test_propose_settings_change_writes_the_format_of_the_app(self):
        root = Path(self.host[3])
        folder = root / "settings-proposals"
        values = {
            "reason": " Needs\nthe folder ", "semantic_memory": False, "coding_worker": {"max_turns": 30}, "autonomy_self_healing": "shadow",
            "add_shared_roots": [{"path": "~/shared", "writable": False}], "backlog_hub": {"hub_path": "/hub", "inbox_folder": ""},
            "changes": [{"project": "Demo", "add_presets": ["swift"], "remove_presets": [], "autonomy_hotspots": [], "autonomy_verify_command": "",
                         "add_ssh_targets": [{"host": "h", "user": "u", "key_name": "id_rsa"}], "remove_ssh_targets": [{"host": "h", "user": "u"}],
                         "approve_mcp_servers": ["linear"], "add_add_ons": ["mail"], "chat_models": {"claude-code": {}}}]}
        names, (reply,) = run_mcp(["--chat", "own", "--root", str(root), "--app-state", "--settings-proposals-dir", str(folder)],
                                  [("propose_settings_change", values)])
        answer = json.loads(reply["content"][0]["text"])
        self.assertEqual(answer.keys(), {"status", "proposal_id", "summary", "message"})
        self.assertEqual(answer["status"], "proposed")
        self.assertRegex(answer["proposal_id"], r"^prop-[0-9a-f]{12}$")
        self.assertIn("Demo: add_presets, autonomy_hotspots", answer["summary"])
        file, = folder.iterdir()
        self.assertEqual(file.name, answer["proposal_id"] + ".json")
        self.assertEqual(file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(file.read_text(encoding="utf-8")), {
            "reason": "Needs\nthe folder", "semanticMemory": False, "codingWorker": {"maxTurns": 30}, "autonomySelfHealing": "shadow",
            "addSharedRoots": [{"path": "~/shared", "writable": False}], "backlogHub": {"hubPath": "/hub", "inboxFolder": ""},
            "changes": [{"project": "Demo", "addPresets": ["swift"], "autonomyHotspots": [], "autonomyVerifyCommand": "",
                         "addSSHTargets": [{"host": "h", "user": "u", "keyName": "id_rsa"}],
                         "removeSSHTargets": [{"host": "h", "user": "u", "keyName": "id_ed25519"}],
                         "approveMCPServers": ["linear"], "addAddOns": ["mail"], "chatModels": {"claude-code": {}}}]})

    def test_park_branch_gate_and_arguments(self):
        folder = Path(self.host[3]) / "batch-pool"
        flag, call = ["--batch-pool", str(folder)], ("park_branch", {"title": "T"})
        for arguments in (self.host, self.host[2:] + flag, self.host + ["--coordinator"] + flag,
                          self.host + ["--references", str(folder / "refs.json")] + flag):
            names, replies = run_mcp(arguments, [call])
            self.assertNotIn(call[0], names)
            self.assertEqual(replies[0]["content"][0]["text"], "Unknown tool")
        invalid = [{}, {"title": " "}, {"title": 1}, {"title": "x" * 201}, {"title": "T", "needs_manual_live": "yes"}, {"title": "T", "verify_hint": "x" * 501},
                   {"title": "T", "verify_hint": None}, {"title": "T", "head_sha": "a" * 40}, {"title": "T", "pinned_head_sha": "a" * 40}, {"title": "T", "worktree": "/"}]
        names, replies = run_mcp(self.host + flag, [(call[0], values) for values in invalid])
        self.assertIn(call[0], names)
        for values, reply in zip(invalid, replies):
            self.assertTrue(reply.get("isError"), values)
        self.assertFalse(folder.exists(), "an invalid call left a request")

    def test_park_branch_mailbox_roundtrip(self):
        folder, requests = Path(self.host[3]) / "batch-pool", []
        folder.mkdir()

        def host_app():
            answers = [{"status": "parked", "message": "ok", "entryID": "E", "poolStatus": "ready", "pinnedHeadSHA": "a" * 40, "baseSHA": "b" * 40,
                        "needsManualLive": True, "superseded": 1}, {"status": "refused", "message": "The worktree has uncommitted changes: a"}]
            deadline = time.monotonic() + 30
            while answers and time.monotonic() < deadline:
                for request in folder.glob("*.request.json"):
                    self.assertEqual(request.stat().st_mode & 0o777, 0o600)
                    requests.append(json.loads(request.read_text()))
                    request.unlink()
                    reply = folder / f"{requests[-1]['id']}.response.json"
                    partial = reply.with_suffix(".tmp")
                    partial.write_text(json.dumps(answers.pop(0)))
                    os.replace(partial, reply)
                time.sleep(0.02)

        app = threading.Thread(target=host_app)
        app.start()
        _, replies = run_mcp(self.host + ["--batch-pool", str(folder)],
                             [("park_branch", {"title": "T", "needs_manual_live": False, "verify_hint": "Look"}), ("park_branch", {"title": "T"})])
        app.join()
        self.assertEqual(json.loads(replies[0]["content"][0]["text"]), {
            "status": "parked", "entry_id": "E", "pool_status": "ready", "pinned_head_sha": "a" * 40, "base_sha": "b" * 40,
            "needs_manual_live": True, "superseded": 1, "message": "ok"})
        self.assertTrue(replies[1].get("isError"))
        self.assertIn("uncommitted", replies[1]["content"][0]["text"])
        own = [{key: value for key, value in request.items() if key not in ("id", "version", "expiresAt")} for request in requests]
        self.assertEqual(own, [{"sourceChatID": "own", "title": "T", "needsManualLive": False, "verifyHint": "Look"}, {"sourceChatID": "own", "title": "T"}])

    def test_self_check_mailbox_roundtrip(self):
        folder = Path(self.host[3]) / "self-check"
        (folder / "runs").mkdir(parents=True)
        run_id, requests = "0f3c1a52-0000-4000-8000-000000000001", []

        def store(status, **more):
            for path in (folder / f"runs/{run_id}.status.json", folder / "latest.status.json"):
                partial = path.with_suffix(".tmp")
                partial.write_text(json.dumps({"run_id": run_id, "scenario": "green_pipeline", "status": status, **more}))
                os.replace(partial, path)

        def host_app():
            answers = [{"ok": True, "run_id": run_id, "scenario": "green_pipeline", "status": "running"},
                       {"ok": False, "error": "rig_busy", "run_id": run_id, "scenario": "green_pipeline"}]
            deadline = time.monotonic() + 30
            while answers and time.monotonic() < deadline:
                for request in folder.glob("*.request.json"):
                    requests.append(json.loads(request.read_text()))
                    request.unlink()
                    if len(requests) == 1:
                        store("running")
                    reply = folder / f"{requests[-1]['id']}.response.json"
                    partial = reply.with_suffix(".tmp")
                    partial.write_text(json.dumps(answers.pop(0)))
                    os.replace(partial, reply)
                time.sleep(0.02)

        app = threading.Thread(target=host_app)
        app.start()
        name, arguments = "run_autonomy_self_check", self.host + ["--autonomy-self-check", str(folder)]
        _, replies = run_mcp(arguments, [(name, {"scenario": "green_pipeline", "wait_seconds": 0}), (name, {})])
        app.join()
        self.assertEqual(json.loads(replies[0]["content"][0]["text"])["status"], "running")
        self.assertTrue(replies[1].get("isError"))
        self.assertIn("rig_busy", replies[1]["content"][0]["text"])
        self.assertIn(run_id, replies[1]["content"][0]["text"])
        self.assertEqual([(request["sourceChatID"], request["scenario"]) for request in requests], [("own", "green_pipeline"), ("own", "all")])

        timer = threading.Timer(1, store, ["passed"], {"report": {"passed": True}})
        timer.start()
        _, replies = run_mcp(arguments, [(name, {"action": "status", "run_id": run_id, "wait_seconds": 20}), (name, {"action": "status"}),
                                         (name, {"action": "status", "run_id": "ffffffff"})])
        timer.join()
        for reply in replies[:2]:
            self.assertEqual(json.loads(reply["content"][0]["text"])["report"], {"passed": True})
        self.assertTrue(replies[2].get("isError"))

    def test_full_tool_list_is_english_and_bounded(self):
        root = Path(self.host[3])
        flags = {"--snapshot": "snapshot.json", "--index": "index.sqlite", "--root": "", "--handoff-inbox": "inbox", "--handoff-plans": "plans",
                 "--cross-review-inbox": "cross-review", "--plan-review": "plan-review", "--backlog-project": "", "--schedule-control": "schedule",
                 "--coding-worker": "worker", "--chat-archive": "archive", "--auto-archive-control": "auto-archive", "--cold-offload-control": "cold-offload", "--chat-control": "control",
                 "--chat-control-token-file": "control/.token", "--autonomy-self-check": "self-check", "--batch-pool": "batch-pool",
                 "--settings-proposals-dir": "settings-proposals"}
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



class AssistantInvestigatorTests(unittest.TestCase):
    """`--assistant-investigator`: one project, no tool that writes, and the git relay."""
    OWN, FOREIGN = "A1111111-2222-4333-8444-555555555555", "B2222222-2222-4333-8444-555555555555"
    GIT = ["git_readonly_status", "git_readonly_log", "git_readonly_show", "git_readonly_diff"]
    CHATS = {"own": "aaaaaaaa-0000-4000-8000-000000000001", "foreign": "aaaaaaaa-0000-4000-8000-000000000002", "unknown": "aaaaaaaa-0000-4000-8000-000000000003"}

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.folder = self.root / "investigator"
        self.folder.mkdir(mode=0o700)
        self.write_scope({"version": 1, "projectID": self.OWN, "projectName": "App"})
        owners = {"own": self.OWN, "foreign": self.FOREIGN, "unknown": None}
        # The `own` entry has no project here, so the app's record decides; `unknown` has none anywhere.
        snapshot = {"chats": [{"id": chat, "title": name, "project": "App", "state": "idle", "messages": [{"role": "user", "text": "needle"}],
                               **({"projectID": self.FOREIGN} if name == "foreign" else {})} for name, chat in self.CHATS.items()]}
        (self.root / "snapshot.json").write_text(json.dumps(snapshot))
        database = sqlite3.connect(self.root / "metadata.sqlite")
        with database:
            database.execute("CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB)")
            database.execute("INSERT INTO state VALUES ('app', ?)", (json.dumps({
                "projects": [{"id": self.OWN, "name": "App", "path": str(self.root)}, {"id": self.FOREIGN, "name": "Other", "path": "/other"}],
                "chats": [{"id": chat, "title": name, **({"projectID": owners[name]} if owners[name] else {})} for name, chat in self.CHATS.items()]}).encode(),))
        database.close()
        index = sqlite3.connect(self.root / "index.sqlite")
        with index:
            index.execute("CREATE TABLE chats (id TEXT PRIMARY KEY, project_id TEXT, project TEXT, project_path TEXT, title TEXT, agent TEXT, archived INTEGER,"
                          " updated REAL, summary TEXT, content_updated REAL, started REAL, message_count INTEGER, first_request TEXT)")
            index.execute("CREATE VIRTUAL TABLE messages USING fts5(chat_id UNINDEXED, position UNINDEXED, role UNINDEXED, date UNINDEXED, text, origin UNINDEXED)")
            for name, chat in self.CHATS.items():
                index.execute("INSERT INTO chats VALUES (?, ?, 'App', '/p', ?, 'Claude', 0, 1, '', 1, 1, 1, 'needle')", (chat, owners[name] or "", name))
                index.execute("INSERT INTO messages VALUES (?, 0, 'user', 1, 'needle', NULL)", (chat,))
        index.close()
        self.arguments = ["--assistant-investigator", str(self.folder), "--snapshot", str(self.root / "snapshot.json"), "--index", str(self.root / "index.sqlite"),
                          "--root", str(self.root)]

    def write_scope(self, scope):
        (self.folder / "scope.json").write_text(scope if isinstance(scope, str) else json.dumps(scope))

    def texts(self, calls, arguments=None):
        return [(reply["content"][0]["text"], bool(reply.get("isError"))) for reply in run_mcp(arguments or self.arguments, calls)[1]]

    def test_no_flag_brings_back_a_tool_that_writes(self):
        flags = ["--handoff-inbox", "--handoff-plans", "--cross-review-inbox", "--plan-review", "--backlog-project", "--backlog-hub", "--schedule-control",
                 "--coding-worker", "--chat-archive", "--auto-archive-control", "--chat-control", "--chat-control-token-file", "--autonomy-self-check", "--batch-pool"]
        extra = [value for flag in flags for value in (flag, str(self.root))] + ["--chat", "own", "--app-state", "--backlog-allow-writes"]
        for more in ([], ["--coordinator"]):
            tools = list_tools(self.arguments + extra + more)
            self.assertEqual([tool["name"] for tool in tools], CROSS_CHAT + ["list_backlog"] + self.GIT)
            self.assertTrue(all(tool["annotations"]["readOnlyHint"] for tool in tools))
            self.assertTrue(all(tool["inputSchema"]["additionalProperties"] is False for tool in tools))
        refused = ["prepare_handoff", "create_handoff_plan", "start_cross_review", "add_backlog_item", "list_scheduled_jobs", "create_scheduled_job", "run_coding_worker",
                   "archive_chat", "configure_auto_archive", "send_chat_message", "park_branch", "run_autonomy_self_check", "request_app_restart", "git_readonly_push"]
        self.assertEqual(self.texts([(name, {}) for name in refused], self.arguments + extra), [("Unknown tool", True)] * len(refused))
        self.assertEqual(self.texts([("review_plan", {"round": 1})], self.arguments + extra), [("Plan review is inactive", True)])
        # An ordinary chat has none of the git tools.
        names, replies = run_mcp(self.arguments[2:], [(self.GIT[0], {})])
        self.assertEqual((names, replies[0]["content"][0]["text"]), (CROSS_CHAT, "Unknown tool"))

    def test_a_missing_or_invalid_scope_stops_the_server(self):
        def start(folder):
            return subprocess.run(["/usr/bin/python3", "-I", str(SERVER), *self.arguments[2:], "--assistant-investigator", folder],
                                  input="", text=True, capture_output=True, timeout=45)
        self.assertEqual(start(str(self.folder)).returncode, 0)
        for scope in ("", "[]", {"version": 2, "projectID": self.OWN}, {"version": True, "projectID": self.OWN}, {"version": 1}, {"version": 1, "projectID": "App"},
                      {"version": 1, "projectID": self.OWN + "\n"}, {"version": 1, "projectID": self.OWN, "projectName": "x" * 4096}):
            self.write_scope(scope)
            self.assertNotEqual(start(str(self.folder)).returncode, 0, scope)
        self.write_scope({"version": 1, "projectID": self.OWN})
        (self.folder / "scope.json").rename(self.root / "scope.json")
        self.assertNotEqual(start(str(self.folder)).returncode, 0, "missing")
        (self.folder / "scope.json").symlink_to(self.root / "scope.json")
        self.assertNotEqual(start(str(self.folder)).returncode, 0, "symlink")
        self.assertNotEqual(start("").returncode, 0, "empty")

    def test_chats_of_other_projects_do_not_exist(self):
        own, hidden = self.CHATS["own"], [self.CHATS["foreign"], self.CHATS["unknown"]]
        listed, searched, found = self.texts([("list_chats", {"filter": "all"}), ("search_chats", {}), ("search_chats", {"query": "needle", "project_id": self.OWN.lower()})])
        for text, failed in (listed, searched, found):
            self.assertFalse(failed, text)
            self.assertIn(own, text)
            for chat in hidden:
                self.assertNotIn(chat, text)
        readers = [("read_chat", "chat_id"), ("chat_outline", "chat_id"), ("read_messages", "chat_id"), ("inspect_chat", "id")]
        for chat in [own] + hidden:
            for (name, _), (text, failed) in zip(readers, self.texts([(name, {key: chat}) for name, key in readers])):
                self.assertEqual(failed, chat != own, (name, text))
        foreign, prefix = self.texts([("search_chats", {"project_id": self.FOREIGN}), ("inspect_chat", {"id": "aaaaaaaa"})])
        self.assertTrue(foreign[1])
        # An ambiguous prefix would name the other chats.
        self.assertEqual((prefix[1], json.loads(prefix[0])["chat_id"]), (False, own))
        # Without the flag every chat is readable.
        for text, failed in self.texts([("read_chat", {"chat_id": hidden[0]}), ("inspect_chat", {"id": hidden[0]})], self.arguments[2:]):
            self.assertFalse(failed, text)

    def test_invalid_git_arguments_leave_no_request(self):
        revisions = ["", " ", "-p", "^HEAD", "a..b", "HEAD:a", "a//b", "HEAD@{1}", "a b", "a\n", "a\u0000", "\ud800", "x" * 201, 1, None]
        paths = ["a", [1], [""], ["/a"], ["../a"], ["a/./b"], ["a//b"], ["a\n"], ["x" * 1025], ["a"] * 51, ["x" * 1000] * 20]
        calls = [("git_readonly_status", {"rev": "HEAD"}), ("git_readonly_show", {}), ("git_readonly_diff", {}), ("git_readonly_show", {"rev": "HEAD", "projectID": self.FOREIGN})]
        calls += [("git_readonly_show", {"rev": value}) for value in revisions] + [("git_readonly_log", {"paths": value}) for value in paths]
        calls += [("git_readonly_log", {"limit": value}) for value in (0, 51, True, "5", 1.5)] + [("git_readonly_log", {"include_patch": "yes"})]
        for call, (text, failed) in zip(calls, self.texts(calls)):
            self.assertTrue(failed, call)
            self.assertNotIn("Switchboard", text, call)
        self.assertEqual([path.name for path in self.folder.iterdir()], ["scope.json"])

    def test_git_mailbox_roundtrip(self):
        requests = []

        def host_app():
            answers = [{"ok": True, "output": "## main", "truncated": False, "omittedSecretFiles": [".env"], "untrustedData": True},
                       {"ok": False, "error": "This reference is not available: x"}, {"ok": "yes", "output": "leak"}]
            deadline = time.monotonic() + 30
            while answers and time.monotonic() < deadline:
                for request in self.folder.glob("*.request.json"):
                    requests.append(json.loads(request.read_text()))
                    request.unlink()
                    reply = self.folder / f"{requests[-1]['id']}.response.json"
                    partial = reply.with_suffix(".tmp")
                    partial.write_text(json.dumps(answers.pop(0)))
                    os.replace(partial, reply)
                time.sleep(0.02)

        app = threading.Thread(target=host_app)
        app.start()
        replies = self.texts([("git_readonly_log", {"rev": "HEAD~1", "limit": 5, "paths": ["a b/"], "include_patch": True}),
                              ("git_readonly_diff", {"base_rev": "x", "head_rev": "y"}), ("git_readonly_status", {})])
        app.join()
        self.assertEqual(json.loads(replies[0][0]), {"output": "## main", "truncated": False, "omitted_secret_files": [".env"], "untrusted_data": True})
        self.assertEqual(replies[1:], [("This reference is not available: x", True), ("git is unavailable", True)])
        self.assertTrue(all(request["version"] == 1 and request["expiresAt"] <= time.time() + 20 for request in requests))
        own = [{key: value for key, value in request.items() if key not in ("id", "version", "expiresAt")} for request in requests]
        project = self.OWN.lower()
        self.assertEqual(own, [{"projectID": project, "operation": "log", "rev": "HEAD~1", "limit": 5, "paths": ["a b/"], "includePatch": True},
                               {"projectID": project, "operation": "diff", "baseRev": "x", "headRev": "y"}, {"projectID": project, "operation": "status"}])


class AssistantDecisionHistoryTests(unittest.TestCase):
    """`assistant_decision_history` (`--app-state`) over `autonomy-ledger.sqlite`."""
    TOOL = "assistant_decision_history"
    APP, OTHER = "A1111111-2222-4333-8444-555555555555", "B2222222-2222-4333-8444-555555555555"
    EMPTY = {"total": 0, "evaluated": 0, "shadow_total": 0, "shadow_evaluated": 0, "live_total": 0, "redos": 0}

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        database = sqlite3.connect(self.root / "metadata.sqlite")
        with database:
            database.execute("CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB)")
            database.execute("INSERT INTO state VALUES ('app', ?)", (json.dumps({"chats": [], "projects": [
                {"id": self.APP, "name": "App", "path": "/app"}, {"id": self.OTHER, "name": "Other", "path": "/other"}]}).encode(),))
        database.close()
        self.arguments = ["--root", str(self.root), "--app-state"]

    def write_ledger(self, redo_target=True):
        """Four decisions, `d4` the newest: two judged ones of the shadow period, a live one with a redo, a dismissed live one."""
        names = ["id", "run_id", "episode_key", "project_id", "mode", "action", "title", "rationale", "item_key", "chat_id", "user_feedback", "override_reason",
                 "feedback_at", "outcome_status", "redo_state", "dismissed_at", "created_at", "updated_at", "redo_idempotency_key"] + ["redo_target_sha"] * redo_target
        rows = [{"id": "d1", "project_id": self.APP, "mode": "shadow", "user_feedback": "agree", "feedback_at": 50},
                {"id": "d2", "project_id": self.OTHER, "mode": "shadow", "rationale": "token ghp_" + "a" * 36},
                {"id": "d3", "project_id": self.APP, "mode": "live", "redo_state": "redo_shipped", "redo_target_sha": "abc", "redo_idempotency_key": "private"},
                {"id": "d4", "project_id": self.APP, "mode": "live", "user_feedback": "no", "dismissed_at": 60}]
        database = sqlite3.connect(self.root / "autonomy-ledger.sqlite")
        with database:
            database.execute(f"CREATE TABLE assistant_decisions ({', '.join(names)})")
            for index, row in enumerate(rows, 1):
                row = {"episode_key": "e", "action": "dispatch_bounded_fix", "title": "T", "created_at": index, "updated_at": index, **row}
                database.execute(f"INSERT INTO assistant_decisions VALUES ({', '.join('?' * len(names))})", [row.get(name) for name in names])
        database.close()

    def call(self, arguments=None, more=(), **values):
        _, (reply,) = run_mcp((arguments or self.arguments) + list(more), [(self.TOOL, values)])
        text = reply["content"][0]["text"]
        return text if reply.get("isError") else json.loads(text)

    def test_only_a_chat_with_app_state_has_it(self):
        self.write_ledger()
        self.assertIn(self.TOOL, [tool["name"] for tool in list_tools(self.arguments)])
        references, scope = self.root / "references.json", self.root / "scope"
        references.write_text("[]")
        scope.mkdir(mode=0o700)
        (scope / "scope.json").write_text(json.dumps({"version": 1, "projectID": self.APP, "projectName": "App"}))
        for refused in (self.arguments[:2], self.arguments + ["--references", str(references)], self.arguments + ["--assistant-investigator", str(scope)]):
            self.assertNotIn(self.TOOL, [tool["name"] for tool in list_tools(refused)], refused)
            self.assertEqual(self.call(refused), "Unknown tool", refused)

    def test_decisions_are_counted_filtered_and_redacted(self):
        self.write_ledger()
        before = (self.root / "autonomy-ledger.sqlite").read_bytes()
        result = self.call()
        self.assertEqual([entry["id"] for entry in result["decisions"]], ["d3", "d2", "d1"])
        self.assertEqual(result["summary"], {"total": 3, "evaluated": 1, "shadow_total": 2, "shadow_evaluated": 1, "live_total": 1, "redos": 1})
        self.assertEqual((result["total"], result["limit"], result["offset"]), (3, 30, 0))
        newest = result["decisions"][0]
        self.assertEqual((newest["project_name"], newest["redo_state"], newest["redo_target_sha"], newest["feedback_at"]), ("App", "redo_shipped", "abc", None))
        self.assertNotIn("private", json.dumps(result))
        self.assertNotIn("ghp_", json.dumps(result))

        def ids(**values):
            return [entry["id"] for entry in self.call(**values)["decisions"]]
        self.assertEqual(ids(include_dismissed=True), ["d4", "d3", "d2", "d1"])
        self.assertEqual(ids(include_dismissed=True, mode="live"), ["d4", "d3"])
        self.assertEqual(ids(project="other"), ["d2"])
        self.assertEqual(ids(project=self.APP.lower()), ["d3", "d1"])
        page = self.call(limit=1, offset=1)
        self.assertEqual(([entry["id"] for entry in page["decisions"]], page["total"]), (["d2"], 3))
        for wrong in ({"mode": "off"}, {"limit": 0}, {"limit": 101}, {"limit": True}, {"offset": -1}, {"include_dismissed": 1}, {"project": " "}, {"project": "None"}, {"sql": "x"}):
            self.assertIsInstance(self.call(**wrong), str, wrong)
        self.assertEqual((self.root / "autonomy-ledger.sqlite").read_bytes(), before)

    def test_a_small_budget_keeps_the_answer_valid(self):
        self.write_ledger()
        text = json.dumps(self.call(more=["--max-observation-bytes", "1200"]), ensure_ascii=False, separators=(",", ":"))
        self.assertLessEqual(len(text.encode()), 1200)

    def test_a_missing_ledger_table_or_column_is_no_error(self):
        empty = self.call()
        self.assertEqual((empty["summary"], empty["decisions"], empty["total"]), (self.EMPTY, [], 0))
        database = sqlite3.connect(self.root / "autonomy-ledger.sqlite")
        database.executescript("CREATE TABLE other (id)")
        database.close()
        self.assertEqual(self.call()["summary"], self.EMPTY)
        (self.root / "autonomy-ledger.sqlite").unlink()
        self.write_ledger(redo_target=False)
        self.assertEqual([entry["redo_target_sha"] for entry in self.call()["decisions"]], [None] * 3)


class PlanDeliveryTests(unittest.TestCase):
    """`delivery_policy` and `release_checkpoint` of `create_handoff_plan`."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        projects = []
        for number, name in enumerate(("App", "Other"), 1):
            (self.root / name).mkdir()
            projects.append({"id": f"{number}1111111-2222-4333-8444-555555555555", "name": name, "path": str(self.root / name)})
        self.plans, inbox = self.root / "plans", self.root / "inbox"
        for folder in (self.plans, inbox):
            folder.mkdir(mode=0o700)
        database = sqlite3.connect(self.root / "metadata.sqlite")
        with database:
            database.execute("CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB)")
            database.execute("INSERT INTO state VALUES ('app', ?)", (json.dumps(
                {"projects": projects, "chats": [{"id": "own", "projectID": projects[0]["id"]}]}).encode(),))
        database.close()
        self.arguments = ["--root", str(self.root), "--chat", "own", "--handoff-inbox", str(inbox), "--handoff-plans", str(self.plans)]

    def create(self, projects, extra=({}, {}, {}), as_json=False, **arguments):
        steps = [{"project": project, "title": "S", "prompt": "Do", **fields} for project, fields in zip(projects, extra)]
        steps = {"steps_json": json.dumps(steps)} if as_json else {"steps": steps}
        _, (reply,) = run_mcp(self.arguments, [("create_handoff_plan", {"title": "P", **steps, **arguments})])
        text = reply["content"][0]["text"]
        if reply.get("isError"):
            return text, None
        result = json.loads(text)
        return result, json.loads((self.plans / f"{result['plan_id']}.json").read_text(encoding="utf-8"))

    def test_the_default_follows_the_steps(self):
        same, cross = ["App", "App"], ["App", "Other"]
        for projects, given, resolved, stored in ((same, None, "plan_branch", "plan_branch"), (same, "per_step", "per_step", "per_step"),
                                                  (same, "plan_branch", "plan_branch", "plan_branch"), (["App"], None, "per_step", None),
                                                  (["App"], "plan_branch", "per_step", "per_step"), (cross, None, "per_step", None),
                                                  (cross, "plan_branch", "per_step", "per_step")):
            with self.subTest(projects=projects, given=given):
                result, plan = self.create(projects, **({} if given is None else {"delivery_policy": given}))
                self.assertEqual((result["delivery_policy"], plan.get("deliveryPolicy")), (resolved, stored))
                self.assertFalse(any("isReleaseCheckpoint" in step for step in plan["steps"]))

    def test_checkpoints_are_stored_only_when_given(self):
        for as_json in (False, True):
            _, plan = self.create(["App"] * 3, ({"release_checkpoint": True}, {"release_checkpoint": False}, {}), as_json)
            self.assertEqual([step.get("isReleaseCheckpoint") for step in plan["steps"]], [True, False, None])

    def test_other_values_and_fields_are_refused(self):
        for value in ("planBranch", "", 1, None, ["plan_branch"]):
            if value is not None:
                self.assertIn("delivery_policy", self.create(["App", "App"], delivery_policy=value)[0])
            error, plan = self.create(["App", "App"], ({"release_checkpoint": value}, {}))
            self.assertIn("release_checkpoint", error)
            self.assertIsNone(plan)
        self.assertIn("Unexpected", self.create(["App", "App"], plan_branch="main")[0])
        self.assertIn("Unexpected", self.create(["App", "App"], ({"delivery_policy": "per_step"}, {}))[0])
        self.assertEqual(list(self.plans.glob("*.json")), [])
        schema = next(tool for tool in list_tools(self.arguments) if tool["name"] == "create_handoff_plan")["inputSchema"]
        step = schema["properties"]["steps"]["items"]
        self.assertEqual(schema["properties"]["delivery_policy"]["enum"], ["plan_branch", "per_step"])
        self.assertEqual(step["properties"]["release_checkpoint"]["type"], "boolean")
        self.assertFalse(schema["additionalProperties"] or step["additionalProperties"])


if __name__ == "__main__":
    unittest.main()
