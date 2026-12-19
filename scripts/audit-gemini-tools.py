#!/usr/bin/env python3
"""Read-only baseline & before/after audit for Gemini (Antigravity) tool use.

Scans Antigravity transcript.jsonl logs under the Switchboard brain directory
for a date window and reports normalized metrics (stdlib only).
"""

from __future__ import annotations

import argparse
import datetime as dt
import glob
import json
import os
import re
import sys
from collections import Counter
from typing import Any

DEFAULT_BRAIN_DIR = os.path.expanduser(
    "~/Library/Application Support/Switchboard/antigravity/.gemini/antigravity-cli/brain"
)

MCP_SCHEMA_RE = re.compile(r"/mcp/([^/]+)/[^/]+\.json$")
TURN_PROGRESS_MARKER = "Summarize the following turn observation JSON into the required JSON object:"
VERIFY_STATUS_PY_RE = re.compile(
    r"(?:verify-project\.py[^\n]*\bstatus\b[^\n]*\|\s*python3?\b|"
    r"python3?\b[^\n]*(?:verify-project\.py\s+status|\.build/verification/status\.json|"
    r"\.system_generated/steps/[^\n]*(?:status|release_slot|waitlist|batches)))",
    re.IGNORECASE,
)


def parse_iso_timestamp(value: str | None) -> dt.datetime | None:
    if not value or not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        parsed = dt.datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def parse_bound(value: str, *, end_of_day: bool = False) -> dt.datetime:
    if len(value) == 10 and re.fullmatch(r"\d{4}-\d{2}-\d{2}", value):
        date = dt.date.fromisoformat(value)
        if end_of_day:
            return dt.datetime(
                date.year, date.month, date.day, 23, 59, 59, 999999, tzinfo=dt.timezone.utc
            )
        return dt.datetime(date.year, date.month, date.day, 0, 0, 0, tzinfo=dt.timezone.utc)
    parsed = parse_iso_timestamp(value)
    if parsed is None:
        raise argparse.ArgumentTypeError(f"Invalid ISO date/timestamp: {value}")
    return parsed


def discover_transcripts(brain_dir: str) -> list[tuple[str, str]]:
    seen: dict[str, str] = {}
    patterns = [
        os.path.join(brain_dir, "*", ".system_generated", "logs", "transcript.jsonl"),
        os.path.join(brain_dir, "*", "transcript.jsonl"),
    ]
    for pattern in patterns:
        for path in sorted(glob.glob(pattern)):
            rel = os.path.relpath(path, brain_dir)
            session_id = rel.split(os.sep, 1)[0]
            if session_id not in seen:
                seen[session_id] = path
    return sorted(seen.items())


def decode_arg(value: Any) -> Any:
    if isinstance(value, str):
        try:
            return json.loads(value)
        except json.JSONDecodeError:
            return value
    return value


def is_slot_displaced(text: str) -> bool:
    if "SlotDisplaced" in text:
        return True
    if '"state": "displaced"' in text or '"state":"displaced"' in text:
        return True
    return False


def audit_transcripts(
    brain_dir: str,
    since: dt.datetime,
    until: dt.datetime | None = None,
    exclude_sessions: set[str] | None = None,
) -> dict[str, Any]:
    excluded = exclude_sessions or set()
    transcripts = discover_transcripts(brain_dir)

    chats = 0
    verify_chats = 0
    regular_user_turns = 0
    planner_turns = 0
    total_tool_calls = 0

    mcp_schema_read = 0
    mcp_schema_by_server: Counter[str] = Counter()
    git_cannot_run_less = 0
    rg_not_found = 0
    slot_displaced = 0
    slot_displaced_chats = 0
    verify_status_py_parsers = 0
    project_diagnostics_total = 0
    project_diagnostics_in_verify_chats = 0
    project_diagnostics_by_op: Counter[str] = Counter()

    tp_sessions = 0
    tp_calls = 0
    tp_input_tokens = 0
    tp_cache_read_tokens = 0
    tp_uncached_input_tokens = 0
    tp_output_tokens = 0

    for session_id, path in transcripts:
        if session_id in excluded:
            continue
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                raw_lines = handle.readlines()
        except OSError:
            continue

        steps_in_window: list[dict[str, Any]] = []
        is_turn_progress = False
        first_user_seen = False

        for line in raw_lines:
            line = line.strip()
            if not line:
                continue
            try:
                step = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(step, dict):
                continue

            if not first_user_seen and step.get("type") == "USER_INPUT":
                first_user_seen = True
                if TURN_PROGRESS_MARKER in str(step.get("content", "")):
                    is_turn_progress = True

            ts = parse_iso_timestamp(step.get("created_at"))
            if ts is None:
                continue
            if ts < since:
                continue
            if until is not None and ts > until:
                continue
            steps_in_window.append(step)

        if not steps_in_window:
            continue

        if is_turn_progress:
            tp_sessions += 1
            for step in steps_in_window:
                if step.get("type") == "PLANNER_RESPONSE":
                    tp_calls += 1
                    in_tok = int(step.get("input_tokens") or 0)
                    cache_tok = int(step.get("cache_read_tokens") or 0)
                    out_tok = int(step.get("output_tokens") or 0)
                    tp_input_tokens += in_tok
                    tp_cache_read_tokens += cache_tok
                    tp_uncached_input_tokens += max(0, in_tok - cache_tok)
                    tp_output_tokens += out_tok
            continue

        chats += 1
        chat_is_verify = False
        chat_diag_calls = 0
        chat_slot_displaced = False

        for step in steps_in_window:
            step_type = step.get("type")
            if step_type == "USER_INPUT":
                regular_user_turns += 1
            elif step_type == "PLANNER_RESPONSE":
                planner_turns += 1
                tool_calls = step.get("tool_calls") or []
                if isinstance(tool_calls, list):
                    for tc in tool_calls:
                        if not isinstance(tc, dict):
                            continue
                        total_tool_calls += 1
                        name = str(tc.get("name") or "")
                        args = tc.get("args") or {}
                        if not isinstance(args, dict):
                            args = {}

                        if name == "read_file":
                            file_path = str(
                                decode_arg(args.get("Path")) or decode_arg(args.get("path")) or ""
                            )
                            match = MCP_SCHEMA_RE.search(file_path)
                            if match:
                                mcp_schema_read += 1
                                mcp_schema_by_server[match.group(1)] += 1
                        elif name == "call_mcp_tool":
                            tool_name = str(decode_arg(args.get("ToolName")) or "")
                            if tool_name == "project_diagnostics":
                                project_diagnostics_total += 1
                                chat_diag_calls += 1
                                tool_args = decode_arg(args.get("Arguments")) or {}
                                op = (
                                    str(tool_args.get("operation") or "<missing>")
                                    if isinstance(tool_args, dict)
                                    else "<invalid>"
                                )
                                project_diagnostics_by_op[op] += 1
                        elif name == "run_command":
                            cmd = str(
                                decode_arg(args.get("CommandLine"))
                                or decode_arg(args.get("command"))
                                or ""
                            )
                            if "verify-project.py" in cmd:
                                chat_is_verify = True
                            if VERIFY_STATUS_PY_RE.search(cmd):
                                verify_status_py_parsers += 1
            else:
                content = str(step.get("content") or "")
                if not content:
                    continue
                if "cannot run less" in content:
                    git_cannot_run_less += 1
                if "command not found: rg" in content or "rg: command not found" in content:
                    rg_not_found += 1
                if is_slot_displaced(content):
                    slot_displaced += 1
                    chat_slot_displaced = True

        if chat_is_verify:
            verify_chats += 1
            project_diagnostics_in_verify_chats += chat_diag_calls
        if chat_slot_displaced:
            slot_displaced_chats += 1

    def ratio(num: float, den: int) -> float:
        return round(num / den, 3) if den > 0 else 0.0

    return {
        "window": {
            "since": since.isoformat(),
            "until": until.isoformat() if until else None,
            "brain_dir": brain_dir,
        },
        "summary": {
            "chats": chats,
            "verify_chats": verify_chats,
            "regular_user_turns": regular_user_turns,
            "planner_turns": planner_turns,
            "total_tool_calls": total_tool_calls,
        },
        "metrics": {
            "mcp_schema_read": mcp_schema_read,
            "mcp_schema_read_per_chat": ratio(mcp_schema_read, chats),
            "mcp_schema_by_server": dict(mcp_schema_by_server.most_common()),
            "git_cannot_run_less": git_cannot_run_less,
            "git_cannot_run_less_per_chat": ratio(git_cannot_run_less, chats),
            "rg_not_found": rg_not_found,
            "rg_not_found_per_chat": ratio(rg_not_found, chats),
            "slot_displaced": slot_displaced,
            "slot_displaced_chats": slot_displaced_chats,
            "verify_status_py_parsers": verify_status_py_parsers,
            "verify_status_py_parsers_per_verify_chat": ratio(
                verify_status_py_parsers, verify_chats
            ),
            "project_diagnostics_total": project_diagnostics_total,
            "project_diagnostics_in_verify_chats": project_diagnostics_in_verify_chats,
            "project_diagnostics_per_verify_chat": ratio(
                project_diagnostics_in_verify_chats, verify_chats
            ),
            "project_diagnostics_by_operation": dict(project_diagnostics_by_op.most_common()),
            "turn_progress_sessions": tp_sessions,
            "turn_progress_calls": tp_calls,
            "turn_progress_input_tokens": tp_input_tokens,
            "turn_progress_cache_read_tokens": tp_cache_read_tokens,
            "turn_progress_uncached_input_tokens": tp_uncached_input_tokens,
            "turn_progress_output_tokens": tp_output_tokens,
            "turn_progress_cache_hit_ratio": ratio(tp_cache_read_tokens, tp_input_tokens),
            "turn_progress_tokens_per_turn": ratio(tp_uncached_input_tokens, regular_user_turns),
            "turn_progress_uncached_per_call": ratio(tp_uncached_input_tokens, tp_calls),
        },
    }


def format_report(report: dict[str, Any]) -> str:
    w = report["window"]
    s = report["summary"]
    m = report["metrics"]
    lines = [
        f"Gemini Tool Use Audit (since={w['since']}"
        + (f", until={w['until']}" if w["until"] else "")
        + ")",
        f"Chats: {s['chats']} (verify_chats={s['verify_chats']}), "
        f"user_turns={s['regular_user_turns']}, planner_turns={s['planner_turns']}, "
        f"tool_calls={s['total_tool_calls']}",
        "",
        f"mcp_schema_read/chat:           {m['mcp_schema_read_per_chat']} "
        f"({m['mcp_schema_read']} total; {m['mcp_schema_by_server']})",
        f"git_cannot_run_less:            {m['git_cannot_run_less']} "
        f"({m['git_cannot_run_less_per_chat']}/chat)",
        f"rg_not_found:                   {m['rg_not_found']} "
        f"({m['rg_not_found_per_chat']}/chat)",
        f"slot_displaced:                 {m['slot_displaced']} "
        f"({m['slot_displaced_chats']} chats)",
        f"verify_status_py_parsers:       {m['verify_status_py_parsers']} "
        f"({m['verify_status_py_parsers_per_verify_chat']}/verify_chat)",
        f"project_diagnostics/verify_chat:{m['project_diagnostics_per_verify_chat']} "
        f"({m['project_diagnostics_in_verify_chats']}/{s['verify_chats']} verify chats; "
        f"{m['project_diagnostics_total']} total; {m['project_diagnostics_by_operation']})",
        f"turn_progress_tokens_per_turn:  {m['turn_progress_tokens_per_turn']} uncached_in/user_turn "
        f"(sessions={m['turn_progress_sessions']}, calls={m['turn_progress_calls']}, "
        f"uncached_in={m['turn_progress_uncached_input_tokens']}, "
        f"cache_read={m['turn_progress_cache_read_tokens']}, "
        f"cache_hit={m['turn_progress_cache_hit_ratio']}, "
        f"avg_uncached/call={m['turn_progress_uncached_per_call']})",
    ]
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Read-only audit of Gemini (Antigravity) tool use metrics."
    )
    parser.add_argument(
        "--since",
        required=True,
        help="Start date/timestamp (UTC), e.g. 2026-12-18 or 2026-12-18T00:00:00Z.",
    )
    parser.add_argument(
        "--until",
        default=None,
        help="Optional end date/timestamp (UTC, inclusive end-of-day for YYYY-MM-DD).",
    )
    parser.add_argument(
        "--brain-dir",
        default=DEFAULT_BRAIN_DIR,
        help="Path to Antigravity brain directory.",
    )
    parser.add_argument(
        "--exclude-session",
        action="append",
        default=[],
        help="Session UUID to exclude (repeatable).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Output machine-readable JSON.",
    )
    args = parser.parse_args(argv)

    since = parse_bound(args.since, end_of_day=False)
    until = parse_bound(args.until, end_of_day=True) if args.until else None

    report = audit_transcripts(
        brain_dir=args.brain_dir,
        since=since,
        until=until,
        exclude_sessions=set(args.exclude_session),
    )
    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(format_report(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
