#!/usr/bin/env python3
"""Prepare PostgreSQL/Supabase migration files for Switchboard User Chrome SQL Editor.

Stdlib only. Safely strips SQL comments outside literals/dollar-quoted blocks,
splits SQL into chunks under UserChromeExtension's 5,000-char `type` limit,
flags queries likely to trigger Supabase's destructive-operation modal, and
generates a read-only pre/post verification SELECT query.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

DEFAULT_CANDIDATE_DIRS = (
    "supabase/migrations",
    "db/migrations",
    "migrations",
    "prisma/migrations",
)
DEFAULT_MAX_CHARS = 4500  # UserChromeExtension controller.js rejects type > 5000 chars
DESTRUCTIVE_RE = re.compile(r"\b(delete|drop|truncate|alter)\b", re.IGNORECASE)
DOLLAR_TAG_RE = re.compile(r"\$([A-Za-z_][A-Za-z0-9_]*)?\$")


def scan_sql_tokens(sql: str) -> list[tuple[str, str]]:
    """Lex PostgreSQL into ('code'|'string'|'ident'|'dollar'|'comment'|'ws', text)."""
    tokens: list[tuple[str, str]] = []
    n = len(sql)
    i = 0

    def push(kind: str, text: str) -> None:
        if not text:
            return
        if tokens and tokens[-1][0] == kind:
            tokens[-1] = (kind, tokens[-1][1] + text)
        else:
            tokens.append((kind, text))

    while i < n:
        ch = sql[i]

        # Line comment: -- ...\n
        if ch == "-" and i + 1 < n and sql[i + 1] == "-":
            end = sql.find("\n", i + 2)
            if end == -1:
                end = n
            push("comment", sql[i:end])
            i = end
            continue

        # Nested block comment: /* ... */
        if ch == "/" and i + 1 < n and sql[i + 1] == "*":
            depth = 1
            j = i + 2
            while j < n and depth > 0:
                if sql[j] == "/" and j + 1 < n and sql[j + 1] == "*":
                    depth += 1
                    j += 2
                elif sql[j] == "*" and j + 1 < n and sql[j + 1] == "/":
                    depth -= 1
                    j += 2
                else:
                    j += 1
            if depth != 0:
                raise ValueError(f"Unterminated block comment at offset {i}")
            push("comment", sql[i:j])
            i = j
            continue

        # Escape string: E'...' or e'...'
        if ch in ("E", "e") and i + 1 < n and sql[i + 1] == "'" and (
            i == 0 or not (sql[i - 1].isalnum() or sql[i - 1] == "_")
        ):
            j = i + 2
            closed = False
            while j < n:
                if sql[j] == "\\" and j + 1 < n:
                    j += 2
                elif sql[j] == "'":
                    if j + 1 < n and sql[j + 1] == "'":
                        j += 2
                    else:
                        j += 1
                        closed = True
                        break
                else:
                    j += 1
            if not closed:
                raise ValueError(f"Unterminated escape string at offset {i}")
            push("string", sql[i:j])
            i = j
            continue

        # Standard single-quoted string: '...'
        if ch == "'":
            j = i + 1
            closed = False
            while j < n:
                if sql[j] == "'":
                    if j + 1 < n and sql[j + 1] == "'":
                        j += 2
                    else:
                        j += 1
                        closed = True
                        break
                else:
                    j += 1
            if not closed:
                raise ValueError(f"Unterminated string literal at offset {i}")
            push("string", sql[i:j])
            i = j
            continue

        # Double-quoted identifier: "..."
        if ch == '"':
            j = i + 1
            closed = False
            while j < n:
                if sql[j] == '"':
                    if j + 1 < n and sql[j + 1] == '"':
                        j += 2
                    else:
                        j += 1
                        closed = True
                        break
                else:
                    j += 1
            if not closed:
                raise ValueError(f"Unterminated double-quoted identifier at offset {i}")
            push("ident", sql[i:j])
            i = j
            continue

        # Dollar-quoted string: $$...$$ or $tag$...$tag$
        if ch == "$":
            match = DOLLAR_TAG_RE.match(sql, i)
            if match:
                tag = match.group(0)
                end = sql.find(tag, match.end())
                if end == -1:
                    raise ValueError(f"Unterminated dollar-quoted block {tag} at offset {i}")
                j = end + len(tag)
                push("dollar", sql[i:j])
                i = j
                continue

        # Whitespace
        if ch.isspace():
            j = i + 1
            while j < n and sql[j].isspace():
                j += 1
            push("ws", sql[i:j])
            i = j
            continue

        # Regular SQL code
        push("code", ch)
        i += 1

    return tokens


def compact_sql(sql: str) -> str:
    """Strip comments and collapse whitespace outside literals and dollar-quoted blocks."""
    out: list[str] = []
    for kind, text in scan_sql_tokens(sql):
        if kind in ("comment", "ws"):
            if out and out[-1] != " ":
                out.append(" ")
        else:
            out.append(text)
    return "".join(out).strip()


def split_chunks(sql: str, max_chars: int = DEFAULT_MAX_CHARS) -> list[str]:
    """Split compacted SQL into chunks <= max_chars without breaking protected literals.

    Invariant: ''.join(chunks) == sql, so sequential `type` insertions reconstruct sql exactly.
    """
    if max_chars < 200:
        raise ValueError("max_chars must be at least 200")
    if len(sql) <= max_chars:
        return [sql] if sql else []

    tokens = scan_sql_tokens(sql)
    # Build atomic units: break unprotected code on whitespace only, keep literals/dollar blocks intact
    # unless a single dollar block itself exceeds max_chars.
    units: list[str] = []
    for kind, text in tokens:
        if kind == "dollar" and len(text) > max_chars:
            # Rare fallback: split large dollar-quoted function body on newline boundaries.
            lines = text.splitlines(keepends=True)
            buf = ""
            for line in lines:
                if len(line) > max_chars:
                    raise ValueError("Single line inside dollar-quoted block exceeds max_chars")
                if buf and len(buf) + len(line) > max_chars:
                    units.append(buf)
                    buf = line
                else:
                    buf += line
            if buf:
                units.append(buf)
        elif len(text) > max_chars:
            raise ValueError(f"Single {kind} token exceeds max_chars ({len(text)} > {max_chars})")
        else:
            units.append(text)

    chunks: list[str] = []
    current = ""
    for unit in units:
        if current and len(current) + len(unit) > max_chars:
            chunks.append(current)
            current = unit
        else:
            current += unit
    if current:
        chunks.append(current)

    assert "".join(chunks) == sql, "Chunk concatenation mismatch"
    assert all(len(c) <= max_chars for c in chunks), "Chunk exceeded max_chars"
    return chunks


def extract_objects(compacted: str) -> dict[str, Any]:
    """Extract top-level DDL targets and idempotency hints from compacted SQL."""
    # Strip dollar-quoted bodies when scanning top-level DDL statements.
    top_level_parts = []
    for kind, text in scan_sql_tokens(compacted):
        if kind == "dollar":
            top_level_parts.append(" $$__BODY__$$ ")
        else:
            top_level_parts.append(text)
    top = "".join(top_level_parts)

    def dedupe(items: list[str]) -> list[str]:
        seen: set[str] = set()
        result: list[str] = []
        for item in items:
            key = item.lower()
            if key not in seen:
                seen.add(key)
                result.append(item)
        return result

    tables = dedupe([
        m.group(2)
        for m in re.finditer(
            r"\bcreate\s+table\s+(if\s+not\s+exists\s+)?([A-Za-z_][A-Za-z0-9_.]*)",
            top,
            re.IGNORECASE,
        )
    ])
    altered_tables = dedupe([
        m.group(1)
        for m in re.finditer(
            r"\balter\s+table\s+(?:if\s+exists\s+)?(?:only\s+)?([A-Za-z_][A-Za-z0-9_.]*)",
            top,
            re.IGNORECASE,
        )
    ])
    functions = dedupe([
        m.group(2)
        for m in re.finditer(
            r"\bcreate\s+(or\s+replace\s+)?function\s+([A-Za-z_][A-Za-z0-9_.]*)",
            top,
            re.IGNORECASE,
        )
    ])
    policies = dedupe([
        f"{m.group(2)}:{m.group(1)}"
        for m in re.finditer(
            r"\bcreate\s+policy\s+([A-Za-z_][A-Za-z0-9_]*)\s+on\s+([A-Za-z_][A-Za-z0-9_.]*)",
            top,
            re.IGNORECASE,
        )
    ])
    indexes = dedupe([
        m.group(1)
        for m in re.finditer(
            r"\bcreate\s+(?:unique\s+)?index\s+(?:concurrently\s+)?(?:if\s+not\s+exists\s+)?([A-Za-z_][A-Za-z0-9_]*)",
            top,
            re.IGNORECASE,
        )
    ])
    cron_jobs = dedupe([
        m.group(1)
        for m in re.finditer(r"\bcron\.schedule\s*\(\s*'([^']+)'", top, re.IGNORECASE)
    ])

    non_idempotent: list[str] = []
    for m in re.finditer(
        r"\bcreate\s+table\s+(if\s+not\s+exists\s+)?([A-Za-z_][A-Za-z0-9_.]*)",
        top,
        re.IGNORECASE,
    ):
        if not m.group(1):
            non_idempotent.append(f"create table {m.group(2)}")
    for m in re.finditer(
        r"\bcreate\s+(or\s+replace\s+)?function\s+([A-Za-z_][A-Za-z0-9_.]*)",
        top,
        re.IGNORECASE,
    ):
        if not m.group(1):
            non_idempotent.append(f"create function {m.group(2)}")

    return {
        "tables": tables,
        "altered_tables": altered_tables,
        "functions": functions,
        "policies": policies,
        "indexes": indexes,
        "cron_jobs": cron_jobs,
        "non_idempotent": dedupe(non_idempotent),
    }


def build_check_sql(objects_list: list[dict[str, Any]]) -> str | None:
    """Build a single read-only SELECT checking created tables and functions."""
    exprs: list[str] = []
    seen_aliases: set[str] = set()

    def alias(prefix: str, name: str) -> str:
        clean = re.sub(r"[^A-Za-z0-9_]", "_", name.split(".")[-1]).lower()
        cand = f"{prefix}_{clean}"[:50]
        base = cand
        idx = 2
        while cand in seen_aliases:
            cand = f"{base}_{idx}"
            idx += 1
        seen_aliases.add(cand)
        return cand

    for objs in objects_list:
        for tbl in objs.get("tables", []):
            qualified = tbl if "." in tbl else f"public.{tbl}"
            exprs.append(f"to_regclass('{qualified}') as {alias('tbl', qualified)}")
        for fn in objs.get("functions", []):
            if "." in fn:
                schema, name = fn.split(".", 1)
            else:
                schema, name = "public", fn
            exprs.append(
                "exists(select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace "
                f"where n.nspname = '{schema}' and p.proname = '{name}') as {alias('fn', name)}"
            )

    if not exprs:
        return None
    return "select " + ", ".join(exprs) + ";"


def git_last_commit(path: Path) -> tuple[str | None, str | None]:
    """Return (YYYY-MM-DD, subject) for the file's last git commit, or (None, None)."""
    try:
        out = subprocess.check_output(
            ["git", "log", "-n", "1", "--format=%cs\t%s", "--", str(path)],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
        if not out:
            return None, None
        parts = out.split("\t", 1)
        return parts[0], (parts[1] if len(parts) > 1 else "")
    except Exception:
        return None, None


def resolve_migrations_dir(explicit: str | None) -> tuple[Path | None, bool]:
    """Return (directory, auto_recursive) using explicit --dir or common project layouts."""
    if explicit:
        p = Path(explicit)
        return (p if p.is_dir() else None), False
    for candidate in DEFAULT_CANDIDATE_DIRS:
        p = Path(candidate)
        if p.is_dir():
            return p, candidate == "prisma/migrations"
    return None, False


def cmd_list(args: argparse.Namespace) -> int:
    root, auto_recursive = resolve_migrations_dir(args.dir)
    if root is None:
        target = args.dir or ", ".join(DEFAULT_CANDIDATE_DIRS)
        print(f"Migrations directory not found (checked: {target})", file=sys.stderr)
        return 1

    cutoff: dt.date | None = None
    if args.since:
        cutoff = dt.date.fromisoformat(args.since)
    elif args.days is not None:
        cutoff = dt.date.today() - dt.timedelta(days=args.days)

    recursive = args.recursive or auto_recursive
    pattern = "**/*.sql" if recursive else "*.sql"
    rows: list[dict[str, Any]] = []
    for path in sorted(root.glob(pattern)):
        if not path.is_file():
            continue
        raw = path.read_text(encoding="utf-8")
        compacted = compact_sql(raw)
        chunks = split_chunks(compacted, args.max_chars)
        git_date, git_subject = git_last_commit(path)
        mtime_date = dt.date.fromtimestamp(path.stat().st_mtime).isoformat()
        effective_date = git_date or mtime_date

        if cutoff is not None and dt.date.fromisoformat(effective_date) < cutoff:
            continue

        rel_name = str(path.relative_to(root)) if recursive else path.name
        rows.append(
            {
                "path": str(path),
                "name": rel_name,
                "date": effective_date,
                "git_subject": git_subject,
                "raw_chars": len(raw),
                "compact_chars": len(compacted),
                "chunk_count": len(chunks),
                "may_prompt_confirm": bool(DESTRUCTIVE_RE.search(compacted)),
            }
        )

    if args.format == "json":
        print(json.dumps(rows, ensure_ascii=False, indent=2))
    else:
        if not rows:
            print("No matching SQL migration files.")
            return 0
        for r in rows:
            confirm = " [confirm-modal]" if r["may_prompt_confirm"] else ""
            chunks_note = f"{r['chunk_count']}ch" if r["chunk_count"] > 1 else "1ch"
            subj = f"  {r['git_subject']}" if r["git_subject"] else ""
            print(
                f"{r['date']}  {r['compact_chars']:5d}c ({chunks_note})  "
                f"{r['name']}{confirm}{subj}"
            )
    return 0


def cmd_prepare(args: argparse.Namespace) -> int:
    prepared: list[dict[str, Any]] = []
    all_objects: list[dict[str, Any]] = []

    for raw_path in args.files:
        path = Path(raw_path)
        if not path.is_file():
            print(f"File not found: {path}", file=sys.stderr)
            return 1
        raw = path.read_text(encoding="utf-8")
        compacted = compact_sql(raw)
        chunks = split_chunks(compacted, args.max_chars)
        objs = extract_objects(compacted)
        all_objects.append(objs)
        prepared.append(
            {
                "path": str(path),
                "name": path.name,
                "raw_chars": len(raw),
                "compact_chars": len(compacted),
                "chunk_count": len(chunks),
                "chunks": chunks,
                "may_prompt_confirm": bool(DESTRUCTIVE_RE.search(compacted)),
                "objects": objs,
            }
        )

    check_sql = build_check_sql(all_objects)
    payload = {"files": prepared, "check_sql": check_sql}

    if args.format == "json":
        print(json.dumps(payload, ensure_ascii=False, indent=2))
    else:
        for item in prepared:
            print(f"=== {item['name']} ({item['compact_chars']} chars, {item['chunk_count']} chunk(s)) ===")
            print(f"may_prompt_confirm: {item['may_prompt_confirm']}")
            if item["objects"]["non_idempotent"]:
                print("non_idempotent:", ", ".join(item["objects"]["non_idempotent"]))
            for idx, chunk in enumerate(item["chunks"], 1):
                print(f"--- chunk {idx}/{item['chunk_count']} ({len(chunk)} chars) ---")
                print(chunk)
        if check_sql:
            print("=== suggested_check_sql ===")
            print(check_sql)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prepare SQL migrations for Supabase SQL Editor via User Chrome.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_list = sub.add_parser("list", help="List migration files with sizes and commit dates.")
    p_list.add_argument(
        "--dir",
        default=None,
        help="Migrations directory (default: auto-detect supabase/migrations, db/migrations, migrations, prisma/migrations).",
    )
    p_list.add_argument("--recursive", action="store_true", help="Search nested subdirectories for *.sql files.")
    p_list.add_argument("--days", type=int, default=None, help="Include migrations from the last N days.")
    p_list.add_argument("--since", default=None, help="Include migrations on or after YYYY-MM-DD.")
    p_list.add_argument("--max-chars", type=int, default=DEFAULT_MAX_CHARS)
    p_list.add_argument("--format", choices=("text", "json"), default="text")
    p_list.set_defaults(func=cmd_list)

    p_prep = sub.add_parser("prepare", help="Compact and chunk SQL migration files for browser typing.")
    p_prep.add_argument("files", nargs="+", help="SQL migration files in execution order.")
    p_prep.add_argument("--max-chars", type=int, default=DEFAULT_MAX_CHARS)
    p_prep.add_argument("--format", choices=("json", "text"), default="json")
    p_prep.set_defaults(func=cmd_prepare)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
