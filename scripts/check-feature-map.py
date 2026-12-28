#!/usr/bin/env python3
"""Verify that every repo-relative file path referenced in guides/FEATURE_MAP.md exists."""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_MAP = ROOT / "guides" / "FEATURE_MAP.md"
PATH_RE = re.compile(
    r"`((?:Sources|Tests|Web|scripts|guides|ChatDirectoryRuntime|BrowserRuntime|"
    r"UserChromeRuntime|UserChromeExtension|FunesRuntime|MailRuntime|WatchdogRuntime|NonoRuntime|"
    r"SandboxRuntime|Skills|\.agents|\.github)/[^`\s]+|"
    r"(?:AGENTS|PERMISSIONS|CHANGELOG|README)\.md|Package\.swift|app-identity\.json)`"
)


def main(argv: list[str]) -> int:
    map_path = Path(argv[1]).resolve() if len(argv) > 1 else DEFAULT_MAP
    display = map_path.relative_to(ROOT) if map_path.is_relative_to(ROOT) else map_path
    if not map_path.is_file():
        print(f"ERROR: feature map not found: {display}", file=sys.stderr)
        return 1
    checked = 0
    missing: list[tuple[int, str]] = []
    for lineno, line in enumerate(map_path.read_text(encoding="utf-8").splitlines(), 1):
        for rel in PATH_RE.findall(line):
            checked += 1
            if not (ROOT / rel).exists():
                missing.append((lineno, rel))
    if checked == 0:
        print(f"ERROR: no file paths found in {display}", file=sys.stderr)
        return 1
    if missing:
        for lineno, rel in missing:
            print(f"{display}:{lineno}: missing path `{rel}`", file=sys.stderr)
        return 1
    print(f"OK: {checked} paths verified in {display}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
