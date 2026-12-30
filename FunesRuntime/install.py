#!/usr/bin/env python3
"""Opt-in installer and verifier for the SHA-256-pinned funes binary and local model weights."""
import sys

sys.dont_write_bytecode = True

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import tempfile
import urllib.request
from pathlib import Path

DEFAULT_ROOT = Path.home() / "Library/Application Support/Switchboard/funes"
LOCK_PATH = Path(__file__).with_name("runtime.lock.json")
MAX_BINARY_BYTES = 250 * 1024 * 1024


def load_lock(path=LOCK_PATH):
    return json.loads(Path(path).read_text(encoding="utf-8"))


def current_platform_key():
    if platform.system() != "Darwin" or platform.machine() not in ("arm64", "aarch64"):
        raise ValueError("funes prebuilt binary requires macOS Apple Silicon (arm64)")
    return "arm64-apple-darwin"


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def binary_path(root):
    return Path(root) / "bin" / "funes"


def hf_home_path(root):
    return Path(root) / "hf-cache"


def verify_binary(root, lock=None):
    lock = lock or load_lock()
    plat = lock["platforms"][current_platform_key()]
    exe = binary_path(root)
    if not exe.is_file() or exe.is_symlink():
        raise ValueError("funes binary is missing")
    actual = sha256_file(exe)
    if actual != plat["sha256"]:
        raise ValueError("funes binary checksum mismatch")
    if not os.access(exe, os.X_OK):
        raise ValueError("funes binary is not executable")
    proc = subprocess.run([str(exe), "--version"], capture_output=True, text=True, timeout=15)
    expected_version = "funes " + lock["version"]
    if proc.returncode != 0 or proc.stdout.strip() != expected_version:
        raise ValueError("unexpected funes version: " + proc.stdout.strip())
    return exe


def has_cached_models(root, lock=None):
    models = (lock or load_lock())["models"]
    hub = hf_home_path(root) / "hub"
    return all(
        any((hub / ("models--" + models[role].replace("/", "--")) / "snapshots").glob("*/model.safetensors"))
        for role in ("embedder", "reranker")
    )


def download_binary(root, lock=None, local_source=None):
    lock = lock or load_lock()
    plat = lock["platforms"][current_platform_key()]
    exe = binary_path(root)
    exe.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if exe.is_file() and not exe.is_symlink():
        try:
            return verify_binary(root, lock)
        except ValueError:
            pass
    with tempfile.TemporaryDirectory(dir=str(exe.parent)) as tmp_dir:
        staged = Path(tmp_dir) / "funes.download"
        digest = hashlib.sha256()
        total = 0
        if local_source:
            with open(local_source, "rb") as src, staged.open("wb") as dst:
                while True:
                    chunk = src.read(1024 * 1024)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > MAX_BINARY_BYTES:
                        raise ValueError("funes binary exceeds size limit")
                    digest.update(chunk)
                    dst.write(chunk)
        else:
            req = urllib.request.Request(plat["url"], headers={"User-Agent": "switchboard-funes-installer/1"})
            with urllib.request.urlopen(req, timeout=120) as resp, staged.open("wb") as dst:
                while True:
                    chunk = resp.read(1024 * 1024)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > MAX_BINARY_BYTES:
                        raise ValueError("funes binary exceeds size limit")
                    digest.update(chunk)
                    dst.write(chunk)
        if digest.hexdigest() != plat["sha256"]:
            raise ValueError("funes download checksum mismatch")
        os.chmod(staged, 0o755)
        proc = subprocess.run([str(staged), "--version"], capture_output=True, text=True, timeout=15)
        expected_version = "funes " + lock["version"]
        if proc.returncode != 0 or proc.stdout.strip() != expected_version:
            raise ValueError("downloaded funes binary failed version check")
        os.replace(str(staged), str(exe))
    return exe


def warm_models(root, exe, lock=None):
    hf_home = hf_home_path(root)
    hf_home.mkdir(parents=True, exist_ok=True, mode=0o700)
    if has_cached_models(root, lock):
        return
    with tempfile.TemporaryDirectory(dir=str(root)) as tmp_dir:
        tmp = Path(tmp_dir)
        home = tmp / "home"
        home.mkdir(mode=0o700)
        sample = tmp / "warmup.funes.jsonl"
        sample.write_text(
            json.dumps({
                "format": 1,
                "session_id": "switchboard-warmup",
                "turn_uuid": "warmup-0",
                "seq": 0,
                "ts": "2026-01-01T00:00:00Z",
                "role": "user",
                "harness": "switchboard",
                "blocks": [{"block_type": "text", "text": "Switchboard semantic memory warmup turn."}],
            }) + "\n",
            encoding="utf-8",
        )
        env = dict(os.environ)
        env["FUNES_HOME"] = str(home)
        env["HF_HOME"] = str(hf_home)
        env["HF_HUB_CACHE"] = str(hf_home / "hub")
        env["DO_NOT_TRACK"] = "1"
        env["FUNES_NO_TELEMETRY"] = "1"
        env["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        env["RAYON_NUM_THREADS"] = "2"
        env["OMP_NUM_THREADS"] = "2"
        env.pop("HF_HUB_OFFLINE", None)
        idx = subprocess.run([str(exe), "index", "--multilingual", "--yes", str(sample)], env=env, capture_output=True, text=True, timeout=600)
        if idx.returncode != 0:
            raise RuntimeError("funes model warmup index failed: " + (idx.stderr or idx.stdout).strip()[:400])
        rec = subprocess.run([str(exe), "recall", "warmup", "-k", "1"], env=env, capture_output=True, text=True, timeout=300)
        if rec.returncode != 0:
            raise RuntimeError("funes model warmup recall failed: " + (rec.stderr or rec.stdout).strip()[:400])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(DEFAULT_ROOT), help="Funes root directory")
    parser.add_argument("--lock", default=str(LOCK_PATH), help="Path to runtime.lock.json")
    parser.add_argument("--verify", action="store_true", help="Verify installed binary and model cache offline")
    parser.add_argument("--skip-models", action="store_true", help="Download/verify binary only without warming model weights")
    parser.add_argument("--binary-source", default=None, help="Optional local binary file (for tests)")
    args = parser.parse_args()
    root = Path(args.root)
    lock = load_lock(args.lock)
    if args.verify:
        exe = verify_binary(root, lock)
        models_ok = args.skip_models or has_cached_models(root, lock)
        print(json.dumps({
            "installed": True,
            "version": lock["version"],
            "binary": str(exe),
            "modelsReady": models_ok,
        }))
        return 0 if models_ok else 2
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    exe = download_binary(root, lock, local_source=args.binary_source)
    if not args.skip_models:
        warm_models(root, exe, lock)
    print(json.dumps({
        "installed": True,
        "version": lock["version"],
        "binary": str(exe),
        "modelsReady": not args.skip_models and has_cached_models(root, lock),
    }))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(json.dumps({"installed": False, "error": str(exc)}), file=sys.stderr)
        sys.exit(1)
