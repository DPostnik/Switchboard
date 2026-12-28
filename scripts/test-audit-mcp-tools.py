#!/usr/bin/env python3
"""Unit tests for scripts/audit-mcp-tools.py."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def _load_audit():
    spec = importlib.util.spec_from_file_location("audit_mcp_tools", ROOT / "scripts/audit-mcp-tools.py")
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class AuditMCPToolsTests(unittest.TestCase):
    def test_collect_audit_covers_all_servers_and_roles(self) -> None:
        mod = _load_audit()
        data = mod.collect_audit()
        servers = data["servers"]
        for key in (
            "switchboard_chats_all",
            "switchboard_browser_all",
            "switchboard_browser_no_eval",
            "switchboard_user_chrome",
            "switchboard_mail_ro",
            "switchboard_mail_rw",
        ):
            self.assertIn(key, servers)
            self.assertGreater(servers[key]["count"], 0)
            self.assertGreater(servers[key]["bytes"], 0)

        # browser_eval is hidden in no-eval mode.
        self.assertEqual(
            servers["switchboard_browser_all"]["count"] - 1,
            servers["switchboard_browser_no_eval"]["count"],
        )
        # Mail RW adds mail_draft + mail_send over RO.
        self.assertEqual(
            servers["switchboard_mail_ro"]["count"] + 2,
            servers["switchboard_mail_rw"]["count"],
        )

        roles_by_name = {r["role"]: r for r in data["roles"]}
        self.assertIn("Coordinator (Overview)", roles_by_name)
        self.assertIn("Wakeup audit (strict Reader, no MCPs)", roles_by_name)
        self.assertEqual(roles_by_name["Wakeup audit (strict Reader, no MCPs)"]["total_tools"], 0)
        self.assertGreaterEqual(roles_by_name["Coordinator (Overview)"]["chats_tools"], 35)

    def test_format_report_contains_summary_sections(self) -> None:
        mod = _load_audit()
        report = mod.format_report(mod.collect_audit())
        self.assertIn("Switchboard MCP Server Totals", report)
        self.assertIn("Coordinator (Overview)", report)


if __name__ == "__main__":
    unittest.main()
