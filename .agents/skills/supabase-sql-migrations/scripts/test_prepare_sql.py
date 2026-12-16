#!/usr/bin/env python3
"""Self-contained unit tests for prepare_sql.py (no external repo dependencies)."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import prepare_sql  # noqa: E402

SAMPLE_MIGRATION = """\
-- Web Push config and subscriptions.
begin;

create table public.demo_config (
    owner uuid primary key,
    token text not null check (token ~ '^[A-Za-z0-9_-]{20,100}$'), -- inline comment
    updated timestamptz not null default now()
);
alter table public.demo_config enable row level security;

create function public.demo_version() returns integer
language sql stable security invoker set search_path = '' as $$
    -- comment inside dollar body stays intact
    select 1;
$$;

create function public.cleanup_demo() returns void
language plpgsql as $fn$
begin
    delete from public.demo_config where updated < now() - interval '30 days';
end
$fn$;

notify pgrst, 'reload schema';
commit;
"""


class PrepareSQLTests(unittest.TestCase):
    def test_compact_preserves_strings_idents_and_dollar_quotes(self) -> None:
        raw = """
        -- leading comment
        begin;
        /* outer /* nested */ comment */
        select 'keep -- inside ''quote''', E'escape \\' -- keep', "weird--ident";
        create function public.demo() returns text language sql as $fn$
        -- comment inside dollar body stays intact with newline
        select 'a -- b';
        $fn$;
        commit; -- trailing
        """
        compacted = prepare_sql.compact_sql(raw)
        self.assertNotIn("leading comment", compacted)
        self.assertNotIn("nested", compacted)
        self.assertNotIn("trailing", compacted)
        self.assertIn("'keep -- inside ''quote'''", compacted)
        self.assertIn(r"E'escape \' -- keep'", compacted)
        self.assertIn('"weird--ident"', compacted)
        self.assertIn("-- comment inside dollar body stays intact with newline\n", compacted)
        self.assertTrue(compacted.startswith("begin; select "))
        self.assertTrue(compacted.endswith("commit;"))

    def test_split_chunks_exact_concatenation_and_bounds(self) -> None:
        stmt = "create table public.t_{i} (id int, label text default 'hello -- {i}');\n"
        raw = "begin;\n" + "".join(stmt.format(i=i) for i in range(40)) + "commit;\n"
        compacted = prepare_sql.compact_sql(raw)
        chunks = prepare_sql.split_chunks(compacted, max_chars=400)
        self.assertGreater(len(chunks), 3)
        self.assertEqual("".join(chunks), compacted)
        for chunk in chunks:
            self.assertLessEqual(len(chunk), 400)
            self.assertEqual(chunk.count("'") % 2, 0)

    def test_prepare_cli_objects_modal_and_check_sql(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mig = Path(tmp) / "202612160001_demo.sql"
            mig.write_text(SAMPLE_MIGRATION, encoding="utf-8")
            out = subprocess.check_output(
                [sys.executable, "-I", str(SCRIPT_DIR / "prepare_sql.py"), "prepare", str(mig)],
                text=True,
            )
            data = json.loads(out)
            item = data["files"][0]
            self.assertEqual(item["chunk_count"], 1)
            self.assertTrue(item["may_prompt_confirm"])
            self.assertIn("public.demo_config", item["objects"]["tables"])
            self.assertIn("public.demo_version", item["objects"]["functions"])
            self.assertIn("public.cleanup_demo", item["objects"]["functions"])
            self.assertIn("create table public.demo_config", item["objects"]["non_idempotent"])
            self.assertIn("to_regclass('public.demo_config')", data["check_sql"])

    def test_list_auto_detects_dir_and_recursive_prisma_layout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            prisma = Path(tmp) / "prisma" / "migrations" / "20261216_init"
            prisma.mkdir(parents=True)
            (prisma / "migration.sql").write_text("select 1;\n", encoding="utf-8")
            out = subprocess.check_output(
                [sys.executable, "-I", str(SCRIPT_DIR / "prepare_sql.py"), "list", "--format", "json"],
                cwd=tmp,
                text=True,
            )
            rows = json.loads(out)
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["name"], os.path.join("20261216_init", "migration.sql"))


if __name__ == "__main__":
    unittest.main()
