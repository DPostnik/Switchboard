#!/usr/bin/env python3
"""Measure Switchboard MCP tool counts, schema bytes, and estimated tokens across all servers and chat roles.

Queries the bundled Python MCP runtimes directly (read-only, no subprocesses or side effects)
using compact UTF-8 JSON (`separators=(",", ":")`) and `ceil(bytes / 4)` token estimates.

Usage:
    python3 -B scripts/audit-mcp-tools.py
    python3 -B scripts/audit-mcp-tools.py --json
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import sys
import types
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent


def compact_bytes(obj: Any) -> int:
    return len(json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8"))


def est_tokens(byte_count: int) -> int:
    return (byte_count + 3) // 4


def _load_module(name: str, path: Path, extra_sys_path: Path | None = None):
    added = False
    if extra_sys_path is not None:
        entry = str(extra_sys_path)
        if entry not in sys.path:
            sys.path.insert(0, entry)
            added = True
    try:
        spec = importlib.util.spec_from_file_location(name, path)
        if spec is None or spec.loader is None:
            raise RuntimeError(f"Cannot load module {name} from {path}")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod
    finally:
        if added:
            sys.path.remove(str(extra_sys_path))


def _chat_directory_tools(cd_mod: Any, flags: dict[str, Any]) -> list[dict[str, Any]]:
    opts = types.SimpleNamespace(
        snapshot=flags.get("snapshot"),
        chat=flags.get("chat", "audit-chat"),
        index=flags.get("index"),
        recipe=flags.get("recipe"),
        root=flags.get("root"),
        references=flags.get("references"),
        diagnostics_project=flags.get("diagnostics_project"),
        host=flags.get("host"),
        no_restart=flags.get("no_restart", False),
        handoff_inbox=flags.get("handoff_inbox"),
        handoff_plans=flags.get("handoff_plans"),
        cross_review_inbox=flags.get("cross_review_inbox"),
        plan_review=flags.get("plan_review"),
        backlog_project=flags.get("backlog_project"),
        backlog_allow_writes=flags.get("backlog_allow_writes", False),
        app_state=flags.get("app_state", False),
        schedule_control=flags.get("schedule_control"),
        coding_worker=flags.get("coding_worker"),
        chat_archive=flags.get("chat_archive"),
        auto_archive_control=flags.get("auto_archive_control"),
        cold_offload_control=flags.get("cold_offload_control"),
        chat_control=flags.get("chat_control"),
        chat_control_token_file=flags.get("chat_control_token_file"),
        coordinator=flags.get("coordinator", False),
    )
    return cd_mod.handle({"method": "tools/list", "params": {}}, opts)["tools"]


def collect_audit() -> dict[str, Any]:
    cd = _load_module("audit_chat_directory", ROOT / "ChatDirectoryRuntime/server.py")
    br = _load_module("audit_browser", ROOT / "BrowserRuntime/server.py", ROOT / "BrowserRuntime")
    uc = _load_module("audit_user_chrome", ROOT / "UserChromeRuntime/server.py")
    ml = _load_module("audit_mail", ROOT / "MailRuntime/server.py")

    existing_dir = str(ROOT / "ChatDirectoryRuntime")

    all_cd_tools = _chat_directory_tools(cd, {
        "snapshot": "/tmp/s.json", "index": "/tmp/i.sqlite", "root": "/tmp/r",
        "diagnostics_project": "/tmp/p", "host": ("/tmp/app", "sub"),
        "handoff_inbox": "/tmp/hi", "handoff_plans": "/tmp/hp",
        "cross_review_inbox": "/tmp/cr", "plan_review": existing_dir,
        "backlog_project": "/tmp/p", "backlog_allow_writes": True,
        "app_state": True, "schedule_control": "/tmp/sc",
        "coding_worker": "/tmp/cw", "chat_archive": "/tmp/ca",
        "auto_archive_control": "/tmp/aa", "cold_offload_control": "/tmp/co",
        "chat_control": "/tmp/cc", "chat_control_token_file": "/tmp/tok",
        "coordinator": True,
    })

    br_all = br.catalog()
    br_no_eval = [t for t in br_all if t["name"] != "browser_eval"]
    uc_all = [uc.tool_schema(op) for op in uc.OPERATIONS]
    ml_ro = list(ml.READ_TOOLS)
    ml_rw = list(ml.READ_TOOLS) + list(ml.WRITE_TOOLS)

    def summarize_tools(tools: list[dict[str, Any]]) -> dict[str, Any]:
        payload_b = compact_bytes({"tools": tools})
        return {
            "count": len(tools),
            "bytes": payload_b,
            "tokens": est_tokens(payload_b),
            "tools": [
                {
                    "name": t["name"],
                    "bytes": compact_bytes(t),
                    "description_bytes": len(t.get("description", "").encode("utf-8")),
                    "schema_bytes": compact_bytes(t.get("inputSchema", {})),
                }
                for t in tools
            ],
        }

    servers = {
        "switchboard_chats_all": summarize_tools(all_cd_tools),
        "switchboard_browser_all": summarize_tools(br_all),
        "switchboard_browser_no_eval": summarize_tools(br_no_eval),
        "switchboard_user_chrome": summarize_tools(uc_all),
        "switchboard_mail_ro": summarize_tools(ml_ro),
        "switchboard_mail_rw": summarize_tools(ml_rw),
    }

    role_specs = [
        (
            "Coordinator (Overview)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                handoff_inbox="/tmp/hi", handoff_plans="/tmp/hp", cross_review_inbox="/tmp/cr",
                backlog_project="/tmp/p", backlog_allow_writes=True,
                app_state=True, chat_archive="/tmp/ca", auto_archive_control="/tmp/aa", cold_offload_control="/tmp/co",
                chat_control="/tmp/cc", chat_control_token_file="/tmp/tok", coordinator=True,
            ),
            ["switchboard_browser_no_eval"],
        ),
        (
            "Operator (Switchboard repo, all-on)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                diagnostics_project="/tmp/p", host=("/tmp/app", "sub"),
                handoff_inbox="/tmp/hi", handoff_plans="/tmp/hp", cross_review_inbox="/tmp/cr",
                backlog_project="/tmp/p", backlog_allow_writes=True,
                app_state=True, schedule_control="/tmp/sc", auto_archive_control="/tmp/aa", cold_offload_control="/tmp/co", coding_worker="/tmp/cw",
            ),
            ["switchboard_browser_all", "switchboard_user_chrome", "switchboard_mail_rw"],
        ),
        (
            "Developer (Switchboard repo, Antigravity + codingWorker)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                diagnostics_project="/tmp/p", host=("/tmp/app", "sub"),
                handoff_inbox="/tmp/hi", handoff_plans="/tmp/hp", cross_review_inbox="/tmp/cr",
                backlog_project="/tmp/p", backlog_allow_writes=True,
                app_state=True, coding_worker="/tmp/cw",
            ),
            ["switchboard_browser_all"],
        ),
        (
            "Developer (generic repo, Claude/Codex)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                diagnostics_project="/tmp/p",
                handoff_inbox="/tmp/hi", handoff_plans="/tmp/hp", cross_review_inbox="/tmp/cr",
                backlog_project="/tmp/p", backlog_allow_writes=True,
                app_state=True,
            ),
            ["switchboard_browser_all"],
        ),
        (
            "Editor (generic repo)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                handoff_inbox="/tmp/hi", handoff_plans="/tmp/hp", cross_review_inbox="/tmp/cr",
                backlog_project="/tmp/p", backlog_allow_writes=True,
            ),
            [],
        ),
        (
            "Reader (generic repo, default browser + RO mail)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                handoff_inbox="/tmp/hi", handoff_plans="/tmp/hp", cross_review_inbox="/tmp/cr",
                backlog_project="/tmp/p", backlog_allow_writes=False,
            ),
            ["switchboard_browser_no_eval", "switchboard_mail_ro"],
        ),
        (
            "Routine operator (scheduled, generic repo)",
            dict(diagnostics_project="/tmp/p", no_restart=True),
            ["switchboard_browser_no_eval"],
        ),
        (
            "Routine operator (scheduled, Switchboard repo)",
            dict(diagnostics_project="/tmp/p", host=("/tmp/app", "sub"), no_restart=True),
            ["switchboard_browser_no_eval"],
        ),
        (
            "Chat search chat",
            dict(snapshot="/tmp/s", index="/tmp/i", root="/tmp/r", recipe="/tmp/rec"),
            [],
        ),
        (
            "Autonomy backlog worker (generic repo, no secrets)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                diagnostics_project="/tmp/p", no_restart=True,
                backlog_project="/tmp/p", backlog_allow_writes=False,
            ),
            ["switchboard_browser_all"],
        ),
        (
            "Autonomy fix worker (Switchboard repo)",
            dict(
                snapshot="/tmp/s", index="/tmp/i", root="/tmp/r",
                diagnostics_project="/tmp/p", host=("/tmp/app", "sub"), no_restart=True,
                backlog_project="/tmp/p", backlog_allow_writes=True,
            ),
            [],
        ),
        (
            "Coding worker (Claude sub-run)",
            dict(diagnostics_project="/tmp/p"),
            [],
        ),
        (
            "Wakeup audit (strict Reader, no MCPs)",
            None,
            [],
        ),
    ]

    roles = []
    for role_name, cd_flags, extra_servers in role_specs:
        if cd_flags is None:
            cd_count, cd_bytes = 0, 0
        else:
            ts = _chat_directory_tools(cd, cd_flags)
            cd_count, cd_bytes = len(ts), compact_bytes({"tools": ts})
        extra_count = sum(servers[s]["count"] for s in extra_servers)
        extra_bytes = sum(servers[s]["bytes"] for s in extra_servers)
        total_count = cd_count + extra_count
        total_bytes = cd_bytes + extra_bytes
        roles.append({
            "role": role_name,
            "chats_tools": cd_count,
            "chats_bytes": cd_bytes,
            "other_servers": extra_servers,
            "other_tools": extra_count,
            "other_bytes": extra_bytes,
            "total_tools": total_count,
            "total_bytes": total_bytes,
            "total_tokens": est_tokens(total_bytes),
        })

    return {"servers": servers, "roles": roles}


def format_report(data: dict[str, Any]) -> str:
    lines = ["=== Switchboard MCP Server Totals ==="]
    for name, info in data["servers"].items():
        lines.append(f"  {name:30s} tools={info['count']:2d}  bytes={info['bytes']:6d} B  est_tok={info['tokens']:5d}")
    lines.append("")
    lines.append("=== Switchboard Chat Role Totals (All Attached MCPs) ===")
    for row in data["roles"]:
        others = ", ".join(row["other_servers"]) if row["other_servers"] else "none"
        lines.append(
            f"  {row['role']:56s} total={row['total_tools']:2d} tools  {row['total_bytes']:6d} B  "
            f"{row['total_tokens']:5d} tok  (chats={row['chats_tools']}, other={others})"
        )
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Audit Switchboard MCP tool counts and schema overhead.")
    parser.add_argument("--json", action="store_true", help="Emit machine-readable JSON")
    args = parser.parse_args(argv)
    data = collect_audit()
    if args.json:
        print(json.dumps(data, indent=2, ensure_ascii=False))
    else:
        print(format_report(data))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
