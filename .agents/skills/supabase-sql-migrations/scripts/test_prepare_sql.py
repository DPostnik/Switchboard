#!/usr/bin/env python3
"""Unit tests for prepare_sql.py."""

from __future__ import annotations

import json
import subprocess
import sys
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[3]
sys.path.insert(0, str(SCRIPT_DIR))

import prepare_sql  # noqa: E402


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
            # Every chunk must keep single-quoted literals balanced
            self.assertEqual(chunk.count("'") % 2, 0)

    def test_all_repo_migrations_prepare_cleanly(self) -> None:
        migrations = sorted((REPO_ROOT / "supabase" / "migrations").glob("*.sql"))
        self.assertGreater(len(migrations), 0)
        for path in migrations:
            raw = path.read_text(encoding="utf-8")
            compacted = prepare_sql.compact_sql(raw)
            chunks = prepare_sql.split_chunks(compacted)
            self.assertEqual("".join(chunks), compacted, msg=path.name)
            self.assertTrue(all(len(c) <= 4500 for c in chunks), msg=path.name)
            objs = prepare_sql.extract_objects(compacted)
            self.assertIsInstance(objs["tables"], list)

    def test_detects_objects_and_modal_for_web_push_migration(self) -> None:
        mig = REPO_ROOT / "supabase" / "migrations" / "202612150002_remote_web_push.sql"
        out = subprocess.check_output(
            [sys.executable, "-I", str(SCRIPT_DIR / "prepare_sql.py"), "prepare", str(mig)],
            text=True,
        )
        data = json.loads(out)
        item = data["files"][0]
        self.assertEqual(item["chunk_count"], 1)
        self.assertTrue(item["may_prompt_confirm"])
        self.assertIn("public.remote_web_push_config", item["objects"]["tables"])
        self.assertIn("public.remote_web_push_subscriptions", item["objects"]["tables"])
        self.assertIn("public.remote_web_push_version", item["objects"]["functions"])
        self.assertIn("create table public.remote_web_push_config", item["objects"]["non_idempotent"])
        self.assertIn("to_regclass('public.remote_web_push_config')", data["check_sql"])


if __name__ == "__main__":
    unittest.main()
