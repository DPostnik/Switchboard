#!/usr/bin/env python3
"""Phase 0 benchmark for huggingface/funes (BAAI/bge-small-en-v1.5) on real RU+EN Switchboard chats.

Reads 50-100 completed transcripts from metadata.sqlite (read-only), exports redacted `.funes.jsonl`
into a temporary isolated FUNES_HOME, runs `funes index` + `funes recall` across RU/EN/mixed queries,
and prints timing and top-k hit-rate metrics without mutating Switchboard state.
"""
import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ChatDirectoryRuntime"))
from _common import StoreError, decode_state_blob  # noqa: E402

DEFAULT_DB = Path.home() / "Library/Application Support/Switchboard/metadata.sqlite"
DEFAULT_BIN = Path.home() / "Library/Application Support/Switchboard/funes/bin/funes"
DEFAULT_HF_HOME = Path.home() / "Library/Application Support/Switchboard/funes/hf-cache"

REDACT_RE = re.compile(
    r"(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})"
)


def export_sample(db_path, out_dir, limit):
    conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    rows = conn.execute(
        "SELECT key, value FROM state WHERE key LIKE 'transcript:%' ORDER BY length(value) DESC LIMIT ?",
        (limit,),
    ).fetchall()
    conn.close()
    exported = 0
    for key, blob in rows:
        chat_id = key.split(":", 1)[1].replace(":", "-")
        try:
            snap = json.loads(decode_state_blob(blob))
        except (StoreError, ValueError) as exc:
            sys.exit(f"Could not decode {key}: {exc}")
        items = snap.get("items") or []
        turns = []
        seq = 0
        for item in items:
            kind = item.get("kind")
            if kind not in ("user", "assistant"):
                continue
            text = REDACT_RE.sub("[REDACTED]", (item.get("text") or "").strip())
            if not text:
                continue
            ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            turns.append({
                "format": 1,
                "session_id": f"sb-{chat_id}",
                "turn_uuid": f"t-{seq}",
                "seq": seq,
                "ts": ts,
                "role": kind,
                "harness": "switchboard",
                "blocks": [{"block_type": "text", "text": text[:16000]}],
            })
            seq += 1
        if not turns:
            continue
        target = Path(out_dir) / f"{chat_id}.funes.jsonl"
        target.write_text("\n".join(json.dumps(t, ensure_ascii=False) for t in turns) + "\n", encoding="utf-8")
        exported += 1
    return exported


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", default=str(DEFAULT_DB))
    parser.add_argument("--bin", default=str(DEFAULT_BIN))
    parser.add_argument("--hf-home", default=str(DEFAULT_HF_HOME))
    parser.add_argument("--limit", type=int, default=75, help="Number of chats to sample (50-100)")
    parser.add_argument("--query", action="append", default=[], help="Custom recall query (repeatable)")
    args = parser.parse_args()

    queries = args.query or [
        "песочница nono и права доступа",
        "sandbox permissions and keychain access",
        "backlog grooming auto-ready decisions",
        "перезапуск приложения и очередь сборки",
    ]
    if not Path(args.bin).is_file():
        sys.exit(f"funes binary not found at {args.bin}; run FunesRuntime/install.py first")
    if not Path(args.db).is_file():
        sys.exit(f"metadata.sqlite not found at {args.db}")

    with tempfile.TemporaryDirectory(prefix="funes-bench-") as tmp:
        tmp_path = Path(tmp)
        exports = tmp_path / "exports"
        home = tmp_path / "home"
        exports.mkdir(mode=0o700)
        home.mkdir(mode=0o700)

        t0 = time.monotonic()
        exported = export_sample(args.db, exports, args.limit)
        export_s = time.monotonic() - t0

        env = dict(os.environ)
        env["FUNES_HOME"] = str(home)
        env["HF_HOME"] = str(args.hf_home)
        env["HF_HUB_CACHE"] = str(Path(args.hf_home) / "hub")
        env["HF_HUB_OFFLINE"] = "1"
        env["DO_NOT_TRACK"] = "1"
        env["FUNES_NO_TELEMETRY"] = "1"
        env["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        env["RAYON_NUM_THREADS"] = "2"
        env["OMP_NUM_THREADS"] = "2"

        t1 = time.monotonic()
        idx = subprocess.run([args.bin, "index", str(exports)], env=env, capture_output=True, text=True)
        index_s = time.monotonic() - t1
        if idx.returncode != 0:
            sys.exit(f"funes index failed: {idx.stderr or idx.stdout}")

        results = []
        for q in queries:
            tq = time.monotonic()
            rec = subprocess.run([args.bin, "recall", q, "-k", "5", "--oneline"], env=env, capture_output=True, text=True)
            dt = time.monotonic() - tq
            hits = [line for line in rec.stdout.splitlines() if "→ get " in line]
            results.append({"query": q, "seconds": round(dt, 3), "hits": len(hits)})

        print(json.dumps({
            "exportedChats": exported,
            "exportSeconds": round(export_s, 3),
            "indexSeconds": round(index_s, 3),
            "queries": results,
        }, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
