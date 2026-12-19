#!/usr/bin/env python3
"""Exercise the review MCP contract without a model call."""
import importlib.util
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest

spec = importlib.util.spec_from_file_location("directory_runtime", Path(__file__).resolve().parents[1] / "ChatDirectoryRuntime/server.py")
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


class PlanReviewToolTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.options = SimpleNamespace(snapshot=None, index=None, root=None, plan_review=directory.name, plan_review_rounds=2)

    def call(self, **args):
        reply = runtime.handle({"method": "tools/call", "params": {"name": "review_plan", "arguments": args}}, self.options)
        return reply if reply.get("isError") else json.loads(reply["content"][0]["text"])

    def test_requires_explicit_app_scope_and_rejects_other_inputs(self):
        del self.options.plan_review
        self.assertEqual(runtime.handle({"method": "tools/list"}, self.options)["tools"], [])
        self.assertTrue(self.call(round=1, material="plan")["isError"])
        self.options.plan_review = str(self.folder)
        self.assertEqual([item["name"] for item in runtime.handle({"method": "tools/list"}, self.options)["tools"]], ["review_plan"])
        for args in ({"round": True}, {"round": 1, "path": "/tmp"}, {"round": 1, "material": "я" * 65_537},
                     {"round": 1, "material": "plan", "reviewer": ""}, {"round": 1, "material": "plan", "reviewer": "a\nb"},
                     {"round": 1, "material": "plan", "reviewer": "x" * 129}, {"round": 1, "material": "plan", "effort": 3},
                     {"round": 1, "material": "plan", "effort": "high\n"}, {"round": 1, "reviewer": "astra"}):
            self.assertTrue(self.call(**args)["isError"])
        self.assertFalse(list(self.folder.iterdir()))

    def test_optional_reviewer_and_effort_round_trip_and_rejected_on_poll(self):
        self.assertEqual(self.call(round=1, material="plan", summary=" Drafted 2 stages ", feedback_summary=" n/a ", reviewer=" gpt-6.2-astra ", effort=" xhigh ")["status"], "pending")
        stored = json.loads((self.folder / "1.request").read_text())
        self.assertEqual(stored, {"material": "plan", "summary": "Drafted 2 stages", "feedback_summary": "n/a", "reviewer": "gpt-6.2-astra", "effort": "xhigh"})
        self.assertTrue(self.call(round=1, reviewer="fable")["isError"])
        self.assertTrue(self.call(round=1, effort="high")["isError"])
        self.assertTrue(self.call(round=1, summary="late")["isError"])
        self.assertTrue(self.call(round=1, feedback_summary="late")["isError"])

    def test_revocation_removes_tool_and_ends_polling(self):
        self.assertEqual(self.call(round=1, material="plan")["status"], "pending")
        (self.folder / "1.request").unlink()
        self.folder.rmdir()
        self.assertEqual(runtime.handle({"method": "tools/list"}, self.options)["tools"], [])
        self.assertTrue(self.call(round=1)["isError"])

    def test_status_and_order_do_not_resubmit(self):
        self.assertTrue(self.call(round=2, material="early")["isError"])
        self.assertEqual(self.call(round=1, material="план")["status"], "pending")
        self.assertTrue(self.call(round=1, material="replacement")["isError"])
        self.assertEqual(json.loads((self.folder / "1.request").read_text())["material"], "план")
        (self.folder / "1.result").write_text(json.dumps({"status": "completed", "findings": "Add a check"}))
        self.assertEqual(self.call(round=1)["findings"], "Add a check")
        self.assertEqual(self.call(round=2, material="revision")["status"], "pending")
        self.assertTrue(self.call(round=3, material="over budget")["isError"])
        (self.folder / "2.result").write_text(json.dumps({"status": "failed", "error": "connection lost"}))
        self.assertEqual(self.call(round=2)["status"], "failed")
        self.assertTrue(self.call(round=2, material="replay")["isError"])

    def test_submit_and_status_are_non_blocking_with_wakeup_flag(self):
        import time
        self.assertFalse(hasattr(runtime, "PLAN_REVIEW_POLL_SECONDS"))
        t0 = time.monotonic()
        submit_reply = self.call(round=1, material="plan")
        submit_elapsed = time.monotonic() - t0
        self.assertEqual(submit_reply, {"status": "pending", "round": 1, "wakeup": True})
        self.assertLess(submit_elapsed, 0.2)

        t1 = time.monotonic()
        status_reply = self.call(round=1)
        status_elapsed = time.monotonic() - t1
        self.assertEqual(status_reply, {"status": "pending", "round": 1, "wakeup": True})
        self.assertLess(status_elapsed, 0.2)


if __name__ == "__main__":
    unittest.main()
