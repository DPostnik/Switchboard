#!/usr/bin/env python3
"""Unit tests for FunesRuntime/server.py, FunesRuntime/install.py, and host_tools funes heavy-task detection."""
import hashlib
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SERVER_SCRIPT = ROOT / "FunesRuntime/server.py"
INSTALL_SCRIPT = ROOT / "FunesRuntime/install.py"


def _load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class FunesRuntimeTests(unittest.TestCase):
    def _rpc(self, extra_args, requests):
        payload = "\n".join(json.dumps(r) for r in requests) + "\n"
        proc = subprocess.run(
            ["/usr/bin/python3", "-I", "-B", str(SERVER_SCRIPT)] + extra_args,
            input=payload,
            text=True,
            capture_output=True,
            timeout=15,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]

    def test_empty_scope_returns_graceful_response(self):
        with tempfile.TemporaryDirectory() as tmp:
            replies = self._rpc(
                ["--bin", "/usr/bin/false", "--funes-home", tmp, "--hf-home", tmp, "--scope", "isolated:abcd1234"],
                [
                    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
                    {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "memory_recall", "arguments": {"query": "test"}}},
                ],
            )
            self.assertEqual(len(replies), 2)
            body = json.loads(replies[1]["result"]["content"][0]["text"])
            self.assertFalse(body["indexed"])
            self.assertEqual(body["scope"], "isolated:abcd1234")
            self.assertTrue(body["untrusted_data"])

    def test_memory_override_parameter_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            replies = self._rpc(
                ["--bin", "/usr/bin/false", "--funes-home", tmp, "--hf-home", tmp, "--scope", "shared:acedia"],
                [
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
                        "name": "memory_recall",
                        "arguments": {"query": "secret", "memory": "/tmp/personal/chunks.lance"},
                    }},
                ],
            )
            self.assertTrue(replies[0]["result"]["isError"])
            self.assertIn("not allowed", replies[0]["result"]["content"][0]["text"])

    def test_bridge_proxies_to_funes_mcp_offline_and_truncates(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            home = tmp_path / "home"
            hf = tmp_path / "hf"
            (home / "memory" / "chunks.lance").mkdir(parents=True)
            mock_bin = tmp_path / "mock_funes.py"
            (tmp_path / "mock_funes.py.fixture").write_text(
                f"#!{sys.executable}\n"
                "import json, os, sys\n"
                "for line in sys.stdin:\n"
                "    msg = json.loads(line)\n"
                "    m = msg.get('method')\n"
                "    if m == 'initialize':\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':{'protocolVersion':'2025-06-18'}}), flush=True)\n"
                "    elif m == 'tools/call':\n"
                "        info = {'offline': os.environ.get('HF_HUB_OFFLINE'), 'home': os.environ.get('FUNES_HOME'), 'args': msg['params']['arguments'], 'pad': 'x' * 500}\n"
                "        print(json.dumps({'jsonrpc':'2.0','id':msg['id'],'result':{'content':[{'type':'text','text':json.dumps(info)}],'isError':False}}), flush=True)\n",
                encoding="utf-8",
            )
            mock_bin.symlink_to(Path(__file__).resolve().parent.parent / "Tests/Fixtures/fixture-launcher")
            replies = self._rpc(
                [
                    "--bin", str(mock_bin),
                    "--funes-home", str(home),
                    "--hf-home", str(hf),
                    "--scope", "personal",
                    "--max-observation-bytes", "220",
                ],
                [
                    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "memory_recall", "arguments": {"query": "hello"}}},
                ],
            )
            text = replies[0]["result"]["content"][0]["text"]
            self.assertFalse(replies[0]["result"]["isError"])
            self.assertIn("scope=personal", text)
            self.assertIn("untrusted_data=true", text)
            self.assertIn('"offline": "1"', text)
            self.assertIn("truncated", text)

    def test_installer_verifies_sha256_and_rejects_mismatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_bin = tmp_path / "fake-funes"
            fake_bin.write_text("#!/bin/sh\necho 'funes 1.15.0'\n", encoding="utf-8")
            digest = hashlib.sha256(fake_bin.read_bytes()).hexdigest()
            lock = tmp_path / "lock.json"
            lock.write_text(json.dumps({
                "version": "1.15.0",
                "platforms": {"arm64-apple-darwin": {"asset": "funes", "url": "https://example.invalid/funes", "sha256": digest}},
            }), encoding="utf-8")
            root = tmp_path / "funes-root"
            proc = subprocess.run(
                ["/usr/bin/python3", "-I", "-B", str(INSTALL_SCRIPT), "--root", str(root), "--lock", str(lock), "--skip-models", "--binary-source", str(fake_bin)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertTrue((root / "bin/funes").is_file())

            # Tamper lock SHA -> verify must fail.
            lock.write_text(json.dumps({
                "version": "1.15.0",
                "platforms": {"arm64-apple-darwin": {"asset": "funes", "url": "https://example.invalid/funes", "sha256": "0" * 64}},
            }), encoding="utf-8")
            bad = subprocess.run(
                ["/usr/bin/python3", "-I", "-B", str(INSTALL_SCRIPT), "--root", str(root), "--lock", str(lock), "--verify", "--skip-models"],
                capture_output=True, text=True, timeout=15,
            )
            self.assertNotEqual(bad.returncode, 0)

    def test_host_tools_recognizes_funes_index_as_heavy_task(self):
        host_tools = _load_module("host_tools_test", ROOT / "ChatDirectoryRuntime/host_tools.py")
        orig = host_tools.diagnostic_command
        try:
            host_tools.diagnostic_command = lambda cmd: "12345  42.5 /Users/me/funes/bin/funes index /Users/me/exports\n"
            res = host_tools._diag_heavy_tasks(composite=True)
            self.assertEqual(res["total"], 1)
            self.assertEqual(res["tasks"][0]["kind"], "funes")
        finally:
            host_tools.diagnostic_command = orig


if __name__ == "__main__":
    unittest.main()
