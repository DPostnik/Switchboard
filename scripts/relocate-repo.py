#!/usr/bin/env python3
"""Safely relocate a Switchboard repository folder with dry-run, verification, and rollback.

Never edits Switchboard's live state database while the app is running. Project registration,
chat sessions (Claude, Codex, ACP/Antigravity), and browser profiles are relocated by the app's
built-in "Choose moved folder..." action after the folder is moved.

Usage (from outside the repository, e.g. `cd ~`):
  python3 /path/to/repo/scripts/relocate-repo.py --to ~/Public/self-projects/switchboard --dry-run
  python3 /path/to/repo/scripts/relocate-repo.py --to ~/Public/self-projects/switchboard --apply
  python3 ~/Public/self-projects/switchboard/scripts/relocate-repo.py --from /old/path --to ~/Public/self-projects/switchboard --verify
  python3 ~/Public/self-projects/switchboard/scripts/relocate-repo.py --from /old/path --to ~/Public/self-projects/switchboard --rollback
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

SCRIPT_REPO = Path(__file__).resolve().parent.parent
HOME = Path.home()


def load_identity(repo: Path) -> dict:
    identity_file = repo / "app-identity.json"
    if identity_file.is_file():
        return json.loads(identity_file.read_text(encoding="utf-8"))
    return {
        "display": {"name": "Switchboard", "executableName": "Switchboard", "bundleName": "Switchboard.app"},
        "stableIds": {
            "bundleId": "local.daniil.switchboard",
            "dataDirName": "Switchboard",
            "cachesDirName": "Switchboard",
            "worktreesDirName": ".switchboard/worktrees",
        },
    }


def encode_claude_project(path: Path) -> str:
    """Matches ClaudeIntegration.transcriptFolder: non-ASCII-alphanumeric becomes '-'."""
    s = str(path.resolve() if path.exists() else path)
    return "".join(ch if ("0" <= ch <= "9" or "A" <= ch <= "Z" or "a" <= ch <= "z") else "-" for ch in s)


def run_cmd(args: list[str], cwd: Path | None = None, check: bool = False) -> subprocess.CompletedProcess:
    return subprocess.run(args, cwd=str(cwd) if cwd else None, text=True, capture_output=True, check=check)


def is_inside(child: Path, parent: Path) -> bool:
    try:
        child.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def check_app_running(executable_name: str) -> tuple[bool | None, str]:
    """Returns (True/False/None if unknown in sandbox, detail)."""
    if os.environ.get("SWITCHBOARD_EXTERNAL_SANDBOX") == "1":
        return None, "inside Switchboard sandbox (run --apply/--rollback from regular Terminal after Cmd+Q)"
    try:
        res = run_cmd(["pgrep", "-x", executable_name])
        if res.returncode == 0 and res.stdout.strip():
            return True, f"running (PIDs: {', '.join(res.stdout.split())})"
        if res.returncode == 1:
            return False, "not running"
        return None, f"unable to check ({res.stderr.strip() or f'exit {res.returncode}'})"
    except OSError as exc:
        return None, f"unable to check ({exc})"


def parse_worktrees(repo: Path) -> list[dict]:
    res = run_cmd(["git", "worktree", "list", "--porcelain"], cwd=repo)
    if res.returncode != 0:
        return []
    items: list[dict] = []
    cur: dict = {}
    for line in res.stdout.splitlines():
        if not line.strip():
            if cur:
                items.append(cur)
                cur = {}
            continue
        if line.startswith("worktree "):
            cur["path"] = line[len("worktree "):]
        elif line.startswith("branch "):
            cur["branch"] = line[len("branch "):]
        elif line == "detached":
            cur["detached"] = True
        elif line.startswith("prunable"):
            cur["prunable"] = True
    if cur:
        items.append(cur)
    for wt in items:
        p = Path(wt["path"])
        wt["exists"] = p.exists()
        if wt["exists"] and p.resolve() != repo.resolve():
            st = run_cmd(["git", "-C", str(p), "status", "--short"])
            wt["dirty_count"] = len([l for l in st.stdout.splitlines() if l.strip()]) if st.returncode == 0 else None
    return items


def check_launch_agents(bundle_id: str) -> list[dict]:
    agents_dir = HOME / "Library/LaunchAgents"
    in_sandbox = os.environ.get("SWITCHBOARD_EXTERNAL_SANDBOX") == "1"
    results = []
    for suffix in ("nightly-tests", "keepalive"):
        label = f"{bundle_id}.{suffix}"
        plist = agents_dir / f"{label}.plist"
        if in_sandbox:
            results.append({"label": label, "plist": str(plist), "exists": None, "readable": False,
                            "error": "hidden inside Switchboard sandbox; checked when run from Terminal"})
            continue
        try:
            exists = plist.exists()
            content = plist.read_text(encoding="utf-8", errors="replace") if exists else ""
            results.append({"label": label, "plist": str(plist), "exists": exists, "readable": True, "content": content})
        except OSError as exc:
            results.append({"label": label, "plist": str(plist), "exists": None, "readable": False, "error": str(exc)})
    return results


def inspect_state(old_path: Path, new_path: Path) -> dict:
    identity = load_identity(old_path if old_path.exists() else new_path)
    display = identity["display"]
    stable = identity["stableIds"]
    old_name = old_path.name
    new_name = new_path.name

    app_running, app_detail = check_app_running(display["executableName"])

    active_repo = old_path if old_path.exists() else new_path
    git_status = run_cmd(["git", "status", "--short"], cwd=active_repo) if active_repo.exists() else None
    dirty_lines = [l for l in (git_status.stdout.splitlines() if git_status and git_status.returncode == 0 else []) if l.strip()]

    remotes = run_cmd(["git", "remote", "-v"], cwd=active_repo) if active_repo.exists() else None
    remote_lines = sorted(set(remotes.stdout.splitlines())) if remotes and remotes.returncode == 0 else []

    worktrees = parse_worktrees(active_repo) if active_repo.exists() else []

    data_root = HOME / "Library/Application Support" / stable["dataDirName"]
    claude_projects = data_root / "claude/projects"
    old_memory = claude_projects / encode_claude_project(old_path) / "memory"
    new_memory = claude_projects / encode_claude_project(new_path) / "memory"

    wt_base = HOME / stable["worktreesDirName"]
    old_wt_dir = wt_base / old_name
    new_wt_dir = wt_base / new_name

    queue_status_file = active_repo / ".build/verification/status.json"
    queue_busy = False
    queue_detail = "not found"
    if queue_status_file.is_file():
        try:
            qdata = json.loads(queue_status_file.read_text(encoding="utf-8"))
            slot = qdata.get("release_slot")
            raw_batches = qdata.get("batches", [])
            batch_items = raw_batches.values() if isinstance(raw_batches, dict) else raw_batches
            active_batches = [b for b in batch_items if isinstance(b, dict) and b.get("status") in ("queued", "running", "building", "testing")]
            queue_busy = bool(slot) or bool(active_batches)
            queue_detail = f"release_slot={slot!r}, active_batches={len(active_batches)}"
        except Exception as exc:
            queue_detail = f"unreadable ({exc})"

    launch_agents = check_launch_agents(stable["bundleId"])

    vercel_file = active_repo / ".vercel/repo.json"
    vercel_info = None
    if vercel_file.is_file():
        try:
            vercel_info = json.loads(vercel_file.read_text(encoding="utf-8"))
        except Exception:
            vercel_info = "unreadable"

    ci_file = active_repo / ".github/workflows/ci.yml"
    ci_has_old_name = old_name in ci_file.read_text(encoding="utf-8") if ci_file.is_file() else False

    refs_to_check = [
        active_repo / "Skills/verify-app/references/projects.md",
        data_root / "AGENTS.md",
    ]
    found_refs = []
    for ref in refs_to_check:
        try:
            if ref.is_file() and old_name in ref.read_text(encoding="utf-8", errors="replace"):
                found_refs.append(str(ref))
        except OSError:
            pass

    return {
        "old_path": str(old_path),
        "new_path": str(new_path),
        "old_exists": old_path.exists(),
        "new_exists": new_path.exists(),
        "cwd_inside_old": is_inside(Path.cwd(), old_path) if old_path.exists() else False,
        "cwd_inside_new": is_inside(Path.cwd(), new_path) if new_path.exists() else False,
        "executable_name": display["executableName"],
        "bundle_name": display["bundleName"],
        "app_running": app_running,
        "app_detail": app_detail,
        "dirty_files": dirty_lines,
        "remotes": remote_lines,
        "worktrees": worktrees,
        "old_memory": {"path": str(old_memory), "exists": old_memory.is_dir(), "files": len(list(old_memory.iterdir())) if old_memory.is_dir() else 0},
        "new_memory": {"path": str(new_memory), "exists": new_memory.is_dir()},
        "old_wt_dir": {"path": str(old_wt_dir), "exists": old_wt_dir.exists()},
        "new_wt_dir": {"path": str(new_wt_dir), "exists": new_wt_dir.exists()},
        "queue_busy": queue_busy,
        "queue_detail": queue_detail,
        "launch_agents": launch_agents,
        "vercel": vercel_info,
        "ci_has_old_name": ci_has_old_name,
        "found_refs": found_refs,
    }


def print_dry_run(info: dict) -> int:
    print("=== REPO RELOCATION DRY RUN (no changes made) ===")
    print(f"From : {info['old_path']} (exists={info['old_exists']})")
    print(f"To   : {info['new_path']} (exists={info['new_exists']})")
    print(f"App  : {info['executable_name']} -> {info['app_detail']}")
    print(f"CWD  : {Path.cwd()} (inside_old={info['cwd_inside_old']})")
    print(f"Git  : {len(info['dirty_files'])} dirty entries; remotes={info['remotes']}")
    if info["dirty_files"]:
        for line in info["dirty_files"][:10]:
            print(f"       {line}")
    print(f"Queue: {info['queue_detail']} (busy={info['queue_busy']})")
    print(f"CI   : .github/workflows/ci.yml mentions old name = {info['ci_has_old_name']}")
    print(f"Vercel: {json.dumps(info['vercel'], ensure_ascii=False)}")

    print("\nWorktrees:")
    for wt in info["worktrees"]:
        flags = []
        if wt.get("prunable"):
            flags.append("prunable")
        if wt.get("dirty_count"):
            flags.append(f"dirty:{wt['dirty_count']}")
        if wt.get("branch"):
            flags.append(wt["branch"])
        print(f"  - {wt['path']} [{', '.join(flags) or 'clean'}]")

    print("\nClaude memory:")
    print(f"  - source: {info['old_memory']['path']} (exists={info['old_memory']['exists']}, files={info['old_memory']['files']})")
    print(f"  - target: {info['new_memory']['path']} (exists={info['new_memory']['exists']})")

    print("\nWorktree container:")
    print(f"  - source: {info['old_wt_dir']['path']} (exists={info['old_wt_dir']['exists']})")
    print(f"  - target: {info['new_wt_dir']['path']} (exists={info['new_wt_dir']['exists']})")

    print("\nLaunchAgents:")
    for agent in info["launch_agents"]:
        if not agent["readable"]:
            print(f"  - {agent['label']}: unreadable in current sandbox ({agent['error']})")
        elif agent["exists"]:
            has_old = Path(info["old_path"]).name in agent["content"]
            print(f"  - {agent['label']}: installed (mentions old path={has_old})")
        else:
            print(f"  - {agent['label']}: not installed")

    print("\nActive text references mentioning old folder name:")
    for ref in info["found_refs"]:
        print(f"  - {ref}")

    print("\nExact steps --apply will run (from Terminal at `cd ~`, AFTER Cmd+Q Switchboard):")
    print(f"  1. Verify {info['executable_name']} is not running, CWD is outside {info['old_path']}, target does not exist, git status is clean.")
    print("  2. Uninstall nightly-tests (and keepalive if installed) LaunchAgent.")
    print("  3. Run `git worktree prune` for prunable worktrees.")
    print(f"  4. Move `{info['old_path']}` -> `{info['new_path']}`.")
    if info["old_wt_dir"]["exists"]:
        print(f"  5. Move `{info['old_wt_dir']['path']}` -> `{info['new_wt_dir']['path']}`.")
    print("  6. Run `git worktree repair` in the new repo for all surviving linked worktrees.")
    if info["old_memory"]["exists"] and not info["new_memory"]["exists"]:
        print(f"  7. Copy Claude memory `{info['old_memory']['path']}` -> `{info['new_memory']['path']}` (keeps old copy for rollback).")
    print("  8. Reinstall nightly-tests LaunchAgent from the new repo path (if it was installed).")
    print("\nManual steps in Switchboard UI after --apply:")
    print(f"  A. Open `{info['new_path']}/build/{info['bundle_name']}` (re-pin Dock icon if pinned).")
    print(f"  B. On project `switchboard`, click 'Choose moved folder...' and select `{info['new_path']}`.")
    print("     (Relocates project path, Claude transcripts + memory, Codex + ACP sessions, and browser profiles.)")
    print("  C. In Project Settings -> Extra folders, update the 2 old paths (Claude memory & worktrees folder).")
    print(f"  D. Run `python3 {info['new_path']}/scripts/relocate-repo.py --from {info['old_path']} --to {info['new_path']} --verify`.")
    print("  E. Rebuild once (`zsh scripts/build-app.sh`) and restart Switchboard.")
    print("\nRollback:")
    print(f"  Quit Switchboard, then from `cd ~` run:")
    print(f"  python3 {info['new_path']}/scripts/relocate-repo.py --from {info['old_path']} --to {info['new_path']} --rollback")
    return 0


def apply_relocation(old_path: Path, new_path: Path, allow_dirty: bool) -> int:
    info = inspect_state(old_path, new_path)
    if not info["old_exists"]:
        sys.exit(f"ERROR: source folder does not exist: {old_path}")
    if info["new_exists"]:
        sys.exit(f"ERROR: target folder already exists: {new_path}")
    if info["cwd_inside_old"]:
        sys.exit(f"ERROR: current working directory is inside {old_path}. Run `cd ~` first.")
    if info["app_running"] is not False:
        sys.exit(f"ERROR: {info['executable_name']} must be closed first ({info['app_detail']}). Quit Switchboard (Cmd+Q) and run from Terminal.")
    if info["dirty_files"] and not allow_dirty:
        sys.exit(f"ERROR: repository has {len(info['dirty_files'])} uncommitted changes. Commit/stash them first (or pass --allow-dirty).")
    if info["queue_busy"]:
        sys.exit(f"ERROR: verification queue is busy ({info['queue_detail']}). Wait until idle.")

    installed_nightly = any(a["label"].endswith(".nightly-tests") and a["exists"] for a in info["launch_agents"])
    installed_keepalive = any(a["label"].endswith(".keepalive") and a["exists"] for a in info["launch_agents"])

    if installed_nightly:
        run_cmd(["zsh", str(old_path / "scripts/install-nightly-tests.sh"), "--uninstall"], check=True)
    if installed_keepalive:
        run_cmd(["zsh", str(old_path / "scripts/install-keepalive.sh"), "--uninstall"], check=True)

    run_cmd(["git", "worktree", "prune"], cwd=old_path, check=True)
    surviving_wts = [w["path"] for w in parse_worktrees(old_path) if Path(w["path"]).resolve() != old_path.resolve()]

    os.rename(old_path, new_path)
    print(f"Moved {old_path} -> {new_path}")

    old_wt_dir = Path(info["old_wt_dir"]["path"])
    new_wt_dir = Path(info["new_wt_dir"]["path"])
    if old_wt_dir.exists() and not new_wt_dir.exists():
        os.rename(old_wt_dir, new_wt_dir)
        print(f"Moved {old_wt_dir} -> {new_wt_dir}")

    repaired_paths = []
    for wt in surviving_wts:
        p = wt
        if p.startswith(str(old_path)):
            p = str(new_path) + p[len(str(old_path)):]
        elif p.startswith(str(old_wt_dir)):
            p = str(new_wt_dir) + p[len(str(old_wt_dir)):]
        if Path(p).exists():
            repaired_paths.append(p)
    if repaired_paths:
        run_cmd(["git", "worktree", "repair", *repaired_paths], cwd=new_path, check=True)
        print(f"Repaired {len(repaired_paths)} linked worktree(s)")

    old_mem = Path(info["old_memory"]["path"])
    new_mem = Path(info["new_memory"]["path"])
    if old_mem.is_dir() and not new_mem.exists():
        new_mem.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(old_mem, new_mem)
        print(f"Copied Claude memory {old_mem} -> {new_mem}")

    if installed_nightly:
        run_cmd(["zsh", str(new_path / "scripts/install-nightly-tests.sh")], check=True)
        print("Reinstalled nightly-tests LaunchAgent from new path")
    if installed_keepalive:
        run_cmd(["zsh", str(new_path / "scripts/install-keepalive.sh")], check=True)
        print("Reinstalled keepalive LaunchAgent from new path")

    print("\nNext steps:")
    print(f"1. Open `{new_path}/build/{info['bundle_name']}`.")
    print(f"2. In Switchboard, select 'Choose moved folder...' on project `switchboard` -> `{new_path}`.")
    print("3. Update `extraRoots` in Project Settings (Claude memory + worktrees folder).")
    print(f"4. Verify: `python3 {new_path}/scripts/relocate-repo.py --from {old_path} --to {new_path} --verify`")
    return 0


def verify_relocation(old_path: Path, new_path: Path) -> int:
    ok = True
    def check(label: str, passed: bool, detail: str) -> None:
        nonlocal ok
        status = "OK" if passed else "FAIL"
        if not passed:
            ok = False
        print(f"[{status}] {label}: {detail}")

    check("Target repo exists", new_path.is_dir(), str(new_path))
    check("Old repo path gone", not old_path.exists(), str(old_path))
    if not new_path.is_dir():
        return 1

    st = run_cmd(["git", "status", "--short"], cwd=new_path)
    check("Git status", st.returncode == 0, "clean" if not st.stdout.strip() else f"{len(st.stdout.splitlines())} modified")

    rem = run_cmd(["git", "ls-remote", "--heads", "origin", "main"], cwd=new_path)
    check("Git remote reachability", rem.returncode == 0, rem.stdout.strip() or rem.stderr.strip())

    wts = parse_worktrees(new_path)
    broken = [w["path"] for w in wts if not w.get("exists") or w.get("prunable") or str(old_path) in w["path"]]
    check("Git worktrees", not broken, f"{len(wts)} total, broken={broken}")

    identity = load_identity(new_path)
    stable = identity["stableIds"]
    new_mem = HOME / "Library/Application Support" / stable["dataDirName"] / "claude/projects" / encode_claude_project(new_path) / "memory"
    check("Claude memory at new path", new_mem.is_dir(), str(new_mem))

    q = run_cmd(["python3", str(new_path / "scripts/verify-project.py"), "status"], cwd=new_path)
    check("Verification queue status", q.returncode == 0, "ok" if q.returncode == 0 else q.stderr.strip())

    for agent in check_launch_agents(stable["bundleId"]):
        if agent["readable"] and agent["exists"]:
            has_new = str(new_path) in agent["content"]
            check(f"LaunchAgent {agent['label']}", has_new, "points to new path" if has_new else "STILL points to old path")

    return 0 if ok else 1


def rollback_relocation(old_path: Path, new_path: Path) -> int:
    info = inspect_state(old_path, new_path)
    if not new_path.exists():
        sys.exit(f"ERROR: target folder does not exist: {new_path}")
    if old_path.exists():
        sys.exit(f"ERROR: original folder already exists: {old_path}")
    if info["cwd_inside_new"]:
        sys.exit(f"ERROR: current working directory is inside {new_path}. Run `cd ~` first.")
    if info["app_running"] is not False:
        sys.exit(f"ERROR: {info['executable_name']} must be closed first ({info['app_detail']}). Quit Switchboard (Cmd+Q) first.")

    installed_nightly = any(a["label"].endswith(".nightly-tests") and a["exists"] for a in info["launch_agents"])
    if installed_nightly:
        run_cmd(["zsh", str(new_path / "scripts/install-nightly-tests.sh"), "--uninstall"], check=True)

    surviving_wts = [w["path"] for w in parse_worktrees(new_path) if Path(w["path"]).resolve() != new_path.resolve()]
    os.rename(new_path, old_path)
    print(f"Restored {new_path} -> {old_path}")

    old_wt_dir = Path(info["old_wt_dir"]["path"])
    new_wt_dir = Path(info["new_wt_dir"]["path"])
    if new_wt_dir.exists() and not old_wt_dir.exists():
        os.rename(new_wt_dir, old_wt_dir)
        print(f"Restored {new_wt_dir} -> {old_wt_dir}")

    repaired_paths = []
    for wt in surviving_wts:
        p = wt
        if p.startswith(str(new_path)):
            p = str(old_path) + p[len(str(new_path)):]
        elif p.startswith(str(new_wt_dir)):
            p = str(old_wt_dir) + p[len(str(new_wt_dir)):]
        if Path(p).exists():
            repaired_paths.append(p)
    if repaired_paths:
        run_cmd(["git", "worktree", "repair", *repaired_paths], cwd=old_path, check=True)

    if installed_nightly:
        run_cmd(["zsh", str(old_path / "scripts/install-nightly-tests.sh")], check=True)

    print(f"Rollback complete. Open `{old_path}/build/{info['bundle_name']}` and choose `{old_path}` in 'Choose moved folder...'.")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Safely relocate a Switchboard repository folder.")
    parser.add_argument("--from", dest="old_path", default=str(SCRIPT_REPO), help="Current repository path")
    parser.add_argument("--to", dest="new_path", help="Target repository path (default: sibling named after display.name)")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", help="Inspect everything and print the plan without changes (default)")
    mode.add_argument("--apply", action="store_true", help="Perform the relocation (app must be closed, run from outside repo)")
    mode.add_argument("--verify", action="store_true", help="Verify post-move health")
    mode.add_argument("--rollback", action="store_true", help="Move the repository back to --from")
    parser.add_argument("--allow-dirty", action="store_true", help="Allow --apply with uncommitted changes")
    parser.add_argument("--json", action="store_true", help="Output --dry-run inspection as JSON")
    args = parser.parse_args()

    old_path = Path(args.old_path).expanduser()
    if args.new_path:
        new_path = Path(args.new_path).expanduser()
    else:
        identity = load_identity(old_path if old_path.exists() else SCRIPT_REPO)
        new_path = old_path.parent / identity["display"]["name"].lower()

    if args.apply:
        return apply_relocation(old_path, new_path, allow_dirty=args.allow_dirty)
    if args.verify:
        return verify_relocation(old_path, new_path)
    if args.rollback:
        return rollback_relocation(old_path, new_path)

    info = inspect_state(old_path, new_path)
    if args.json:
        print(json.dumps(info, indent=2, ensure_ascii=False))
        return 0
    return print_dry_run(info)


if __name__ == "__main__":
    raise SystemExit(main())
