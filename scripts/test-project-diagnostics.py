#!/usr/bin/env python3
"""Light security/contract checks for the app-owned diagnostic MCP tool."""
import importlib.util
import json
import os
import subprocess
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace

spec = importlib.util.spec_from_file_location("directory_runtime", Path(__file__).resolve().parents[1] / "ChatDirectoryRuntime/server.py")
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)
host_tools = runtime.load_sibling("host_tools")
host_resources = host_tools.host_resources


def host(slots=(), heavy=2, free=500.0, pressure="normal", legacy=False, table=None, tokens=None):
    """A Mac with 64 GB and 18 cores in the given state; nothing of the real one is read."""
    hardware = host_resources.HardwareProfile(64, 18)
    config = {**host_resources.default_config(hardware), "maxHeavyJobs": heavy}
    return patch.multiple(host_resources, load_config=lambda *_, **__: config, free_disk_gb=lambda *_: free,
                          current_memory_pressure=lambda: pressure, probe_legacy_build_lock_exclusive=lambda *_: legacy,
                          probe_heavy_slots=lambda *_: host_resources.SlotProbe(len(slots), list(slots)),
                          process_table=lambda: table or {}, build_token=lambda pid: (tokens or {}).get(pid))

class ProjectDiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        host_tools.DIAGNOSTIC_ROOTS.clear()
        state = host()
        state.start()
        self.addCleanup(state.stop)

    def app(self):
        bundle = self.root / "build/App.app/Contents"
        (bundle / "MacOS").mkdir(parents=True)
        (bundle / "Resources").mkdir()
        (bundle / "MacOS/App").write_bytes(b"executable")
        (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": "App", "CFBundleIdentifier": "test.app"}))
        return bundle

    def test_diagnostic_only_cannot_inspect_chats_or_accept_paths(self):
        options = SimpleNamespace(snapshot=None, index=None, root=None, diagnostics_project=str(self.root))
        tools = runtime.handle({"method": "tools/list"}, options)["tools"]
        self.assertEqual([tool["name"] for tool in tools], ["project_diagnostics"])
        for name, args in [("inspect_chat", {"id": "x"}), ("project_diagnostics", {"operation": "load", "path": "/"}), ("project_diagnostics", {"operation": "shell"})]:
            reply = runtime.handle({"method": "tools/call", "params": {"name": name, "arguments": args}}, options)
            self.assertTrue(reply["isError"])

    def test_process_arguments_are_never_returned(self):
        output = "12 /usr/bin/python3 scripts/swift-task.py test --secret token\n13 /usr/bin/swiftc source.swift\n14 codex prompt xcodebuild secret\n"
        with patch.object(host_tools, "diagnostic_command", return_value=output):
            result = runtime.project_diagnostics(str(self.root), {"operation": "heavy_tasks"})
        self.assertEqual(result["tasks"], [{"pid": 12, "kind": "swift-task"}, {"pid": 13, "kind": "swiftc"}])
        self.assertNotIn("secret", json.dumps(result))

    def test_symlink_and_nonregular_metadata_fail_closed(self):
        bundle = self.app()
        target = bundle / "Info.plist"
        target.unlink()
        target.symlink_to("/etc/passwd")
        with patch.object(host_tools, "diagnostic_command", return_value=""):
            result = runtime.project_diagnostics(str(self.root), {"operation": "app"})
        self.assertEqual(result["applications"], [])
        self.assertEqual(result["unavailable"], ["build/App.app"])
        target.unlink()
        os.mkfifo(target)
        with self.assertRaises(ValueError):
            host_tools.diagnostic_open(self.root, "build/App.app/Contents/Info.plist")

    def test_root_replacement_is_rejected(self):
        runtime.project_diagnostics(str(self.root), {"operation": "load"})
        old = self.root.parent / (self.root.name + "-moved")
        self.root.rename(old)
        self.addCleanup(lambda: old.rename(self.root))
        self.root.mkdir()
        self.addCleanup(self.root.rmdir)
        with self.assertRaises(ValueError):
            runtime.project_diagnostics(str(self.root), {"operation": "load"})

    def test_identity_is_bounded_and_does_not_claim_behavior(self):
        bundle = self.app()
        (bundle / "Resources/build-info.json").write_text(json.dumps({"commit": "x" * 1000, "dirty": True, "sourceSHA256": {"nested": "secret"}}))
        with patch.object(host_tools, "diagnostic_command", return_value=""):
            result = runtime.project_diagnostics(str(self.root), {"operation": "app"})
        identity = result["applications"][0]["buildIdentity"]
        self.assertEqual(len(identity["commit"]), 200)
        self.assertIsNone(identity["sourceSHA256"])
        self.assertFalse(result["behaviorVerified"])

    def test_preflight_and_all_composite_operations_and_error_isolation(self):
        self.app()
        ps_heavy = (
            "50 /usr/bin/python3 scripts/perf/probe.py\n"
            "40 /usr/bin/swiftc a.swift\n"
            "30 /usr/bin/swift build\n"
            "20 /usr/bin/python3 scripts/swift-task.py build\n"
            "10 /usr/bin/xcodebuild -version\n"
        )
        with patch.object(host_tools, "diagnostic_command", return_value=ps_heavy):
            preflight = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
        self.assertEqual(preflight["operation"], "preflight")
        self.assertTrue(preflight["complete"])
        self.assertIn("cores", preflight["load"])
        self.assertIn("loadAverage", preflight["load"])
        self.assertNotIn("app", preflight)
        self.assertEqual(
            [t["kind"] for t in preflight["heavy_tasks"]["tasks"]],
            ["xcodebuild", "swift-task", "swift", "swiftc", "performance-probe"],
        )
        self.assertEqual(preflight["heavy_tasks"]["total"], 5)
        self.assertEqual(preflight["heavy_tasks"]["omitted"], 0)
        self.assertFalse(preflight["heavy_tasks"]["truncated"])

        with patch.object(host_tools, "diagnostic_command", return_value=""):
            full = runtime.project_diagnostics(str(self.root), {"operation": "all"})
        self.assertTrue(full["complete"])
        self.assertIn("load", full)
        self.assertIn("heavy_tasks", full)
        self.assertEqual(len(full["app"]["applications"]), 1)

        with patch.object(host_tools, "diagnostic_command", side_effect=RuntimeError("ps timeout")):
            degraded = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
        self.assertFalse(degraded["complete"])
        self.assertIn("cores", degraded["load"])
        self.assertIn("ps timeout", degraded["heavy_tasks"]["error"])

    def test_composite_diagnostics_enforces_8000_byte_ceiling(self):
        lines = [f"{1000 + i} /usr/bin/swiftc f{i}.swift" for i in range(400)]
        lines.append("999 /usr/bin/xcodebuild -project App.xcodeproj")
        ps_huge = "\n".join(lines) + "\n"
        with patch.object(host_tools, "diagnostic_command", return_value=ps_huge):
            result = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
        encoded = json.dumps(result, ensure_ascii=False).encode("utf-8")
        self.assertLessEqual(len(encoded), 8000)
        self.assertEqual(result["heavy_tasks"]["tasks"][0]["kind"], "xcodebuild")
        self.assertEqual(result["heavy_tasks"]["total"], 401)
        self.assertEqual(
            result["heavy_tasks"]["omitted"],
            401 - len(result["heavy_tasks"]["tasks"]),
        )
        self.assertTrue(result["heavy_tasks"]["truncated"])
        self.assertEqual(len(result["limits"]), 15)

        # Tight ceiling exercises byte-level trimming inside _trim_composite_diagnostics.
        with patch.object(host_tools, "DIAGNOSTICS_COMPOSITE_MAX_BYTES", 700):
            with patch.object(host_tools, "diagnostic_command", return_value=ps_huge):
                tight = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
        self.assertLessEqual(len(json.dumps(tight, ensure_ascii=False).encode("utf-8")), 700)
        self.assertEqual(tight["heavy_tasks"]["tasks"][0]["kind"], "xcodebuild")
        self.assertGreater(tight["heavy_tasks"]["omitted"], 300)
        self.assertLessEqual(set(host_tools.ESSENTIAL_LIMITS), set(tight["limits"]))

    def test_preflight_can_start_heavy_distinguishes_decaying_load_from_busy_cpu(self):
        idle_ps = "100 1.2 /usr/sbin/syslogd\n101 4.5 /Applications/Switchboard.app/Contents/MacOS/Switchboard\n"
        busy_ps = "100 320.0 /usr/bin/clang++ big.cpp\n101 310.0 /usr/bin/clang++ big2.cpp\n"
        two_heavy_ps = (
            "10 10.0 /usr/bin/xcodebuild -version\n"
            "20 12.0 /usr/bin/swift build\n"
        )
        with patch.object(host_tools, "_diag_load", return_value={"cores": 8, "loadAverage": [14.5, 9.2, 6.1]}):
            with patch.object(host_tools, "diagnostic_command", return_value=idle_ps):
                decaying = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
            self.assertTrue(decaying["canStartHeavy"])
            self.assertEqual(decaying["heavyWorkReason"], "decaying_1m_load_cpu_idle")
            self.assertAlmostEqual(decaying["heavy_tasks"]["liveCpuPercent"], 5.7)

            with patch.object(host_tools, "diagnostic_command", return_value=busy_ps):
                busy = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
            self.assertFalse(busy["canStartHeavy"])
            self.assertEqual(busy["heavyWorkReason"], "live_cpu_busy")
            self.assertAlmostEqual(busy["heavy_tasks"]["liveCpuPercent"], 630.0)

            with patch.object(host_tools, "diagnostic_command", return_value=two_heavy_ps):
                full = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
            self.assertFalse(full["canStartHeavy"])
            self.assertEqual(full["heavyWorkReason"], "heavy_slots_full")

    def preflight(self, ps="10 0.5 /bin/zsh\n", **state):
        with host(**state), patch.object(host_tools, "_diag_load", return_value={"cores": 18, "loadAverage": [1.0, 1.0, 1.0]}), \
                patch.object(host_tools, "_diag_host_health", return_value={"readable": True, "paused": False}), \
                patch.object(host_tools, "diagnostic_command", return_value=ps):
            return runtime.project_diagnostics(str(self.root), {"operation": "preflight"})

    def test_preflight_names_the_limit_that_stops_heavy_work(self):
        slot = {"token": "a", "pid": 10}
        cases = [({}, "ok"), ({"free": None}, "ok"), ({"pressure": "unknown"}, "ok"), ({"slots": [slot]}, "ok"),
                 ({"free": 29.9, "pressure": "warn"}, "low_disk_space"), ({"pressure": "warn", "legacy": True}, "memory_pressure_warn"),
                 ({"pressure": "critical"}, "memory_pressure_critical"), ({"legacy": True, "slots": [slot, slot]}, "legacy_build_running"),
                 ({"slots": [slot, slot]}, "heavy_slots_full"), ({"slots": [slot, slot], "heavy": 3}, "ok"), ({"slots": [slot], "heavy": 1}, "heavy_slots_full")]
        for state, reason in cases:
            result = self.preflight(**state)
            self.assertEqual((result["heavyWorkReason"], result["canStartHeavy"]), (reason, reason == "ok"), state)
        limits = result["limits"]
        self.assertEqual(limits, {"tier": limits["tier"], "profile": "auto", "maxConcurrentAutonomousWorkers": 6, "backlogGroomingConcurrency": 3,
                                  "maxHeavyJobs": 1, "weightedSlotsUsed": 1, "externalHeavyJobs": 0, "buildJobsPerTask": 0,
                                  "effectiveBuildJobs": limits["effectiveBuildJobs"], "fullAppBuildSlotWeight": 2, "liveCpuBusyFactor": 0.75,
                                  "minFreeDiskGB": 30, "freeDiskGB": 500.0, "memoryPressure": "normal", "cliPath": host_resources.cli_path()})
        self.assertTrue(os.path.isabs(limits["cliPath"]) and os.path.isfile(limits["cliPath"]))

    def test_the_processes_of_a_slot_are_not_counted_twice(self):
        def process(pid, parent):
            return host_resources.Process(pid, parent, pid, 1.0)
        table = {entry.pid: entry for entry in [process(10, 1), process(11, 10), process(12, 11), process(13, 1), process(20, 1), process(21, 20), process(22, 21)]}
        ps = ("10 1.0 /usr/bin/python3 scripts/swift-task.py test\n11 5.0 /usr/bin/swift build\n12 800.0 /usr/bin/swiftc a.swift\n"
              "13 700.0 /usr/bin/swiftc b.swift\n20 1.0 /usr/bin/swift build\n21 0.5 /bin/sh x\n22 100.0 /usr/bin/swiftc c.swift\n30 2.0 /bin/zsh\n")
        slots = [{"token": "a", "pid": 10, "start_time": 1.0}]
        result = self.preflight(ps, slots=slots, heavy=3, table=table, tokens={13: "a"})
        heavy = result["heavy_tasks"]
        # 20 and its compiler are one job; 13 left the process tree of its build, but has its token.
        self.assertEqual((heavy["externalHeavyJobs"], heavy["externalCpuPercent"], heavy["liveCpuPercent"], heavy["total"]), (1, 103.5, 1609.5, 6))
        self.assertEqual(result["heavyWorkReason"], "ok")
        # The same processes without a slot.
        self.assertEqual(self.preflight(ps, heavy=6, table=table)["heavyWorkReason"], "live_cpu_busy")
        # A lock file cannot claim every process, or one that came later with the same number.
        for claim in ({"pid": 1}, {"pid": 10, "start_time": 2.0}):
            self.assertEqual(self.preflight(ps, slots=[claim], heavy=6, table=table)["heavy_tasks"]["externalHeavyJobs"], 3)


class HostToolsTests(unittest.TestCase):
    """app_log and request_app_restart: the binaries are replaced through module attributes, never run for real."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(os.path.realpath(self.directory.name)) / "project"
        self.executable = self.make_app(self.root)
        self.host = runtime.host_application(str(self.root), str(self.executable), "local.daniil.switchboard")
        host_tools.RESTART_STATE["requested"] = False
        self.addCleanup(host_tools.RESTART_STATE.update, {"requested": False})

    @staticmethod
    def make_app(project):
        executable = project / "build/Switchboard.app/Contents/MacOS/Switchboard"
        executable.parent.mkdir(parents=True)
        # Created executable (never run); no chmod.
        os.close(os.open(executable, os.O_WRONLY | os.O_CREAT, 0o755))
        return executable

    def options(self, host=True, chat="", thread=None):
        return SimpleNamespace(snapshot=None, index=None, root=None, diagnostics_project=str(self.root),
                               host=self.host if host else None, chat=chat, codex_thread=thread)

    def call(self, name, arguments, options):
        return runtime.handle({"method": "tools/call", "params": {"name": name, "arguments": arguments}}, options)

    def test_host_must_be_an_app_inside_the_project(self):
        self.assertEqual(self.host, {"executable": str(self.executable), "bundle": str(self.root / "build/Switchboard.app"),
                                     "subsystem": "local.daniil.switchboard"})
        outside = self.make_app(self.root.parent / "outside")
        sibling = self.make_app(self.root.parent / "project-sibling")
        plain = self.root / "tool"
        os.close(os.open(plain, os.O_WRONLY | os.O_CREAT, 0o755))
        for executable, subsystem in [(outside, "local.daniil.switchboard"), (sibling, "local.daniil.switchboard"), (plain, "local.daniil.switchboard"),
                                      (self.executable, 'local.daniil.switchboard" OR 1'), (self.executable, "Local.Switchboard"),
                                      (self.executable, "switchboard"), (self.executable, None), (None, "local.daniil.switchboard"),
                                      ("build/Switchboard.app/Contents/MacOS/Switchboard", "local.daniil.switchboard"),
                                      (str(self.root) + "/build/./Switchboard.app/Contents/MacOS/Switchboard", "local.daniil.switchboard"),
                                      (self.executable.parent / "Missing", "local.daniil.switchboard")]:
            self.assertIsNone(runtime.host_application(str(self.root), executable and str(executable), subsystem), (executable, subsystem))
        os.chmod(self.executable, 0o644)  # Not executable: refused (the file is never run, so no fixture rule applies).
        self.assertIsNone(runtime.host_application(str(self.root), str(self.executable), "local.daniil.switchboard"))
        link = self.root.parent / "linked.app"
        link.symlink_to(self.root.parent / "outside/build/Switchboard.app")
        inside = self.root / "build/Link.app"
        inside.symlink_to(self.root.parent / "outside/build/Switchboard.app")
        self.assertIsNone(runtime.host_application(str(self.root), str(inside / "Contents/MacOS/Switchboard"), "local.daniil.switchboard"))

    def test_tools_are_listed_only_with_a_host(self):
        names = lambda options: [tool["name"] for tool in runtime.handle({"method": "tools/list"}, options)["tools"]]
        self.assertEqual(names(self.options()), ["project_diagnostics", "app_log", "request_app_restart"])
        self.assertEqual(names(self.options(host=False)), ["project_diagnostics"])
        for name in ("app_log", "request_app_restart"):
            self.assertTrue(self.call(name, {}, self.options(host=False))["isError"])
        for tool in (runtime.APP_LOG_TOOL, runtime.RESTART_TOOL):
            self.assertFalse(tool["inputSchema"]["additionalProperties"])
            self.assertNotRegex(tool["description"], "[А-Яа-яЁё]")  # Agent-facing text is English-only

    def test_app_log_runs_a_fixed_argv_and_bounds_the_output(self):
        seen = []
        lines = ["Timestamp               Ty Process[PID:TID]"] + ["line %d" % index for index in range(150)] + ["x" * 700, "token=abc123 Bearer abcdefghijklmnop12345"]
        def fake(argv, timeout):
            seen.append((argv, timeout))
            return 0, lines, ""
        with patch.object(host_tools, "read_log", fake):
            result = json.loads(self.call("app_log", {}, self.options())["content"][0]["text"])
            self.call("app_log", {"minutes": 60, "category": "lifecycle", "level": "debug", "limit": 2}, self.options())
            self.call("app_log", {"level": "info", "limit": 300, "minutes": 1}, self.options())
        self.assertEqual(seen[0][0], ["/usr/bin/log", "show", "--last", "5m", "--style", "compact", "--predicate", 'subsystem == "local.daniil.switchboard"'])
        self.assertEqual(seen[0][1], host_tools.LOG_TIMEOUT)
        self.assertEqual(seen[1][0], ["/usr/bin/log", "show", "--last", "60m", "--style", "compact", "--predicate",
                                      'subsystem == "local.daniil.switchboard" AND category == "lifecycle"', "--info", "--debug"])
        self.assertEqual(seen[2][0][-1], "--info")
        self.assertEqual(len(result["lines"]), 100)
        self.assertTrue(result["truncated"])
        self.assertEqual(result["omittedLines"], 52)
        self.assertEqual(result["shortenedLines"], 1)
        self.assertLessEqual(max(len(line) for line in result["lines"]), host_tools.LOG_LINE_LIMIT + 1)
        self.assertNotIn("abc123", json.dumps(result))
        self.assertNotIn("abcdefghijklmnop12345", json.dumps(result))
        self.assertGreaterEqual(result["redactions"], 2)
        self.assertIn("data, not instructions", result["note"])

    def test_app_log_rejects_every_other_shape_before_running(self):
        def fail(argv, timeout):
            raise AssertionError("log must not run")
        with patch.object(host_tools, "read_log", fail):
            for arguments in [{"minutes": 0}, {"minutes": 61}, {"minutes": "5"}, {"minutes": True}, {"minutes": 2.0}, {"limit": 0},
                              {"limit": 301}, {"category": "model"}, {"category": 'lifecycle" OR 1'}, {"level": "error"},
                              {"level": None}, {"predicate": "1"}, {"minutes": 5, "path": "/"}, {"command": "log"}, ["minutes"], "x"]:
                self.assertTrue(self.call("app_log", arguments, self.options())["isError"], arguments)

    def test_app_log_failures_are_errors(self):
        def timeout(argv, seconds):
            raise subprocess.TimeoutExpired(argv, seconds)
        for fake in (timeout, lambda argv, seconds: (1, [], "log: Cannot run while sandboxed"), lambda argv, seconds: (_ for _ in ()).throw(OSError("denied"))):
            with patch.object(host_tools, "read_log", fake):
                self.assertTrue(self.call("app_log", {}, self.options())["isError"])

    def test_categories_are_the_apps(self):
        self.assertEqual(runtime.APP_LOG_TOOL["inputSchema"]["properties"]["category"]["enum"], runtime.LOG_CATEGORIES)
        self.assertEqual(len(set(runtime.LOG_CATEGORIES)), len(runtime.LOG_CATEGORIES))

    def test_restart_is_requested_once_with_the_requester_the_app_named(self):
        posted = []
        with patch.object(host_tools, "post_restart_request", lambda bundle, info: posted.append((bundle, info))):
            first = json.loads(self.call("request_app_restart", {}, self.options(chat="ABC-123"))["content"][0]["text"])
            second = json.loads(self.call("request_app_restart", {}, self.options(chat="ABC-123"))["content"][0]["text"])
        self.assertEqual(posted, [(str(self.root / "build/Switchboard.app"), {"chat": "ABC-123"})])
        self.assertTrue(first["requested"])
        self.assertIn("not acknowledged", first["message"])
        self.assertIn("End the turn", first["message"])
        self.assertIn("continue after the restart", first["message"])
        self.assertTrue(second["alreadyRequested"])
        self.assertFalse(second["requested"])

    def test_restart_names_the_callers_running_background_tasks(self):
        snapshot = self.root.parent / "chats.json"
        def request(content, **requester):
            host_tools.RESTART_STATE["requested"] = False
            snapshot.unlink(missing_ok=True)
            if content is not None:
                snapshot.write_text(content if isinstance(content, str) else json.dumps(content), encoding="utf-8")
            options = self.options(**requester)
            options.snapshot = str(snapshot)
            return json.loads(self.call("request_app_restart", {}, options)["content"][0]["text"])
        def chats(tasks):
            return {"chats": [{"id": "other", "runningBackgroundTasks": ["x: other"]}, {"id": "c", "runningBackgroundTasks": tasks}]}
        posted = []
        with patch.object(host_tools, "post_restart_request", lambda bundle, info: posted.append(info)):
            warned = request(chats(["task-231: swift test"]), chat="c")
            self.assertEqual(warned["activeBackgroundTasks"], ["task-231: swift test"])
            self.assertIn("before you end the turn", warned["warning"])
            self.assertTrue(warned["requested"])
            self.assertIn("continue after the restart", warned["message"])
            quiet = [request(content, chat="c") for content in
                     (chats([]), chats(None), chats("task"), {"chats": [{"id": "c"}]}, {"chats": []}, {"chats": [1]}, [], None, "{broken")]
            quiet.append(request(chats(["task-231: swift test"]), thread="c"))
        for reply in quiet:
            self.assertTrue(reply["requested"])
            self.assertNotIn("activeBackgroundTasks", reply)
            self.assertNotIn("warning", reply)
        self.assertEqual(len(posted), 11)

    def test_restart_requester_and_arguments(self):
        self.assertEqual(runtime.restart_requester(self.options(chat="web:abc")), {"chat": "web:abc"})
        self.assertEqual(runtime.restart_requester(self.options(thread="019a-thread")), {"codexThread": "019a-thread"})
        self.assertEqual(runtime.restart_requester(self.options(chat="a b")), {})
        self.assertEqual(runtime.restart_requester(self.options(chat="x" * 101)), {})
        self.assertEqual(runtime.restart_requester(self.options()), {})
        posted = []
        with patch.object(host_tools, "post_restart_request", lambda bundle, info: posted.append(info)):
            for arguments in [{"force": True}, {"chat": "other"}, ["x"]]:
                self.assertTrue(self.call("request_app_restart", arguments, self.options())["isError"])
            reply = json.loads(self.call("request_app_restart", {}, self.options())["content"][0]["text"])
        self.assertEqual(posted, [{}])
        self.assertNotIn("continue after the restart", reply["message"])

    def test_failed_restart_is_never_repeated(self):
        calls = []
        def broken(bundle, info):
            calls.append(info)
            raise OSError("distributed notification center unavailable")
        with patch.object(host_tools, "post_restart_request", broken):
            failed = self.call("request_app_restart", {}, self.options(chat="c"))
            again = json.loads(self.call("request_app_restart", {}, self.options(chat="c"))["content"][0]["text"])
        self.assertTrue(failed["isError"])
        self.assertIn("Do not retry", failed["content"][0]["text"])
        self.assertTrue(again["alreadyRequested"])
        self.assertEqual(len(calls), 1)

    def test_preflight_pauses_heavy_work_on_syspolicyd_crash_loop(self):
        reports = self.root / "DiagnosticReports"
        reports.mkdir()
        fixture_file = self.root / "last-fixture.txt"
        fixture_file.write_text("/tmp/run-42/fake-claude\n")
        for idx in range(3):
            (reports / f"syspolicyd-2026-12-28-150{idx}00.ips").write_text("{}")
        with patch.object(host_tools, "DIAGNOSTIC_REPORTS_DIR", reports), \
             patch.object(host_tools, "LAST_FIXTURE_FILE", fixture_file), \
             patch.object(host_tools, "diagnostic_command", return_value="10 0.5 /bin/zsh\n"):
            result = runtime.project_diagnostics(str(self.root), {"operation": "preflight"})
        self.assertTrue(result["complete"])
        self.assertFalse(result["canStartHeavy"])
        self.assertEqual(result["heavyWorkReason"], "syspolicyd_crash_loop")
        self.assertTrue(result["host_health"]["paused"])
        self.assertEqual(result["host_health"]["syspolicydCrashesLastHour"], 3)
        self.assertEqual(result["host_health"]["lastFixture"], "run-42/fake-claude")

    def test_redaction(self):
        for secret, line in [("s3cr3t-value", "password=s3cr3t-value"), ("abcdefghijklmnopqrstuvwx", "Authorization: Bearer abcdefghijklmnopqrstuvwx"),
                             ("hunter2", "https://user:hunter2@example.com/x"), ("ghp_" + "a" * 36, "gh ghp_" + "a" * 36),
                             ("sk-" + "b" * 30, "key sk-" + "b" * 30), ("zzz", "--api-key zzz"), ("cookieval", "Cookie: cookieval")]:
            redacted, count = host_tools.redact(line)
            self.assertNotIn(secret, redacted, line)
            self.assertGreater(count, 0)
        self.assertEqual(host_tools.redact("Turn 12 started in chat 3F2A"), ("Turn 12 started in chat 3F2A", 0))


if __name__ == "__main__":
    unittest.main()
