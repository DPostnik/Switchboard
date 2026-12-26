"""Read-only token/turn usage summary tool (`usage_summary`) for Switchboard.

Gated by `--app-state`.
- Phase 3a: B-tree range scan over `timing:` and `usage:` in `metadata.sqlite`.
- Phase 3b: Optional bounded scan of Claude Code subagent transcripts (`agent-*.jsonl` under `claude/projects/`)
  with `realpath` containment, `O_NOFOLLOW`, `S_ISREG`, mtime pre-filter, 200-file / 64 MiB caps, and
  `(message.id, requestId)` max-deduplication matching `ClaudeUsageMeter`.
- Coding worker runs (`codingWorker` and `codingWorkerHistory` of each chat in the app state) and refused calls
  (`coding-workers/<chat>/rejections.jsonl`, read with the same path checks and its own file and byte caps).
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import json
import os
import re
import sqlite3
import stat
import time
from datetime import datetime, timezone


_COMMON_MODULE = None
MAX_SUBAGENT_FILES = 200
MAX_TOP_CODING_WORKERS = 5
MAX_CODING_WORKER_GOAL_CHARS = 80
CODING_WORKER_VERIFICATION_STATUSES = ("passed", "passed_then_modified", "failed", "in_flight", "ran_unverified", "not_run")
MAX_REJECTION_FILES = 200
MAX_REJECTION_FILE_BYTES = 256 * 1024  # `server.py` keeps 500 short lines per chat.
REJECTION_REASON = re.compile(r"[a-z_]{1,64}")
MAX_SUBAGENT_BYTES = 64 * 1024 * 1024
MAX_SUBAGENT_WINDOW_SECONDS = 7 * 86400 + 3600  # 7 days + 1 h DST margin


def _common():
    global _COMMON_MODULE
    if _COMMON_MODULE is not None:
        return _COMMON_MODULE
    existing = sys.modules.get("_swb_chatdir__common")
    if existing is not None:
        _COMMON_MODULE = existing
        return _COMMON_MODULE
    mod_path = os.path.join(os.path.dirname(os.path.realpath(__file__)), "_common.py")
    spec = importlib.util.spec_from_file_location("_swb_chatdir__common", mod_path)
    if spec is None or spec.loader is None:
        raise RuntimeError("Runtime module _common.py is unavailable")
    module = importlib.util.module_from_spec(spec)
    sys.modules["_swb_chatdir__common"] = module
    try:
        spec.loader.exec_module(module)
    except Exception as exc:
        sys.modules.pop("_swb_chatdir__common", None)
        raise RuntimeError(f"Failed to load _common.py: {exc}") from None
    _COMMON_MODULE = module
    return _COMMON_MODULE


def _non_neg_int(val):
    if type(val) is int and val >= 0:
        return val
    return None


def _empty_totals():
    return {
        "turns": 0,
        "duration_seconds": 0,
        "input_tokens": 0,
        "cached_tokens": 0,
        "uncached_tokens": 0,
        "output_tokens": 0,
        "total_tokens": 0,
    }


def _parse_iso_unix(raw):
    if not isinstance(raw, str) or not raw:
        return None
    try:
        dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        return dt.timestamp()
    except ValueError:
        return None


def _local_bucket_day(ts):
    return datetime.fromtimestamp(ts, timezone.utc).astimezone().strftime("%Y-%m-%d")


def _local_bucket_hour(ts):
    return datetime.fromtimestamp(ts, timezone.utc).astimezone().strftime("%Y-%m-%dT%H:00")


def _scan_claude_subagents(
    root,
    since_ts,
    until_ts,
    chats_by_native_id,
    projects_by_id,
    target_project_id,
    target_chat_id,
    target_native_id,
):
    """Safely scan `claude/projects/**/agent-*.jsonl` subagent transcripts (never main session files)."""
    common = _common()
    base = os.path.join(str(root), "claude", "projects")
    summary = {
        "included": True,
        "files_scanned": 0,
        "scan_truncated": False,
        "calls": 0,
        "input_tokens": 0,
        "cached_tokens": 0,
        "uncached_tokens": 0,
        "output_tokens": 0,
        "total_tokens": 0,
        "top_subagents": [],
    }
    if not os.path.isdir(base) or os.path.islink(base):
        return summary, []

    base_real = os.path.realpath(base)
    candidate_files = []
    # Walk without following symlinks; skip any symlinked directory or file.
    for dirpath, dirnames, filenames in os.walk(base_real, followlinks=False):
        # Prune symlinks in-place so os.walk never traverses outside base_real.
        dirnames[:] = [
            d for d in sorted(dirnames)
            if not os.path.islink(os.path.join(dirpath, d))
        ]
        real_dir = os.path.realpath(dirpath)
        if real_dir != base_real and not real_dir.startswith(base_real + os.sep):
            dirnames[:] = []
            continue
        rel_parts = os.path.relpath(real_dir, base_real).split(os.sep) if real_dir != base_real else []
        # Subagent files live at `<slug>/<sessionId>/subagents/agent-*.jsonl` (len == 3)
        # or legacy `<slug>/agent-*.jsonl` (len == 1).
        parent_session_hint = None
        if len(rel_parts) == 3 and rel_parts[2] == "subagents" and common.UUID.fullmatch(rel_parts[1]):
            parent_session_hint = rel_parts[1].lower()
        elif len(rel_parts) != 1:
            continue
        if target_native_id and parent_session_hint and parent_session_hint != target_native_id:
            continue
        for fname in sorted(filenames):
            if not (fname.startswith("agent-") and fname.endswith(".jsonl")):
                continue
            fpath = os.path.join(real_dir, fname)
            if os.path.islink(fpath):
                continue
            try:
                st = os.lstat(fpath)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode):
                continue
            if since_ts is not None and st.st_mtime < since_ts:
                continue
            candidate_files.append((st.st_mtime, fpath, fname, parent_session_hint))

    # Most recently modified first so if caps hit, freshest data is kept.
    candidate_files.sort(key=lambda item: item[0], reverse=True)
    if len(candidate_files) > MAX_SUBAGENT_FILES:
        candidate_files = candidate_files[:MAX_SUBAGENT_FILES]
        summary["scan_truncated"] = True

    # Deduplicate streaming assistant records per (message.id, requestId) using max, matching ClaudeUsageMeter.
    dedup = {}  # dedup_key -> dict
    total_bytes = 0
    for _, fpath, fname, parent_session_hint in candidate_files:
        real_file = os.path.realpath(fpath)
        if not real_file.startswith(base_real + os.sep):
            continue
        if total_bytes >= MAX_SUBAGENT_BYTES:
            summary["scan_truncated"] = True
            break
        try:
            fd = os.open(real_file, os.O_RDONLY | os.O_NOFOLLOW)
        except OSError:
            continue
        try:
            fst = os.fstat(fd)
            if not stat.S_ISREG(fst.st_mode):
                os.close(fd)
                continue
            handle = os.fdopen(fd, "rb")
        except OSError:
            try:
                os.close(fd)
            except OSError:
                pass
            continue
        summary["files_scanned"] += 1
        agent_stem = fname[len("agent-"):-len(".jsonl")]
        line_no = 0
        with handle:
            for raw_line in handle:
                line_no += 1
                total_bytes += len(raw_line)
                if total_bytes > MAX_SUBAGENT_BYTES:
                    summary["scan_truncated"] = True
                    break
                try:
                    rec = json.loads(raw_line.decode("utf-8", "replace"))
                except ValueError:
                    continue
                if not isinstance(rec, dict) or rec.get("type") != "assistant":
                    continue
                ts = _parse_iso_unix(rec.get("timestamp"))
                if ts is None:
                    continue
                if since_ts is not None and ts < since_ts:
                    continue
                if until_ts is not None and ts >= until_ts:
                    continue
                msg = rec.get("message")
                if not isinstance(msg, dict):
                    continue
                usage = msg.get("usage")
                if not isinstance(usage, dict):
                    continue
                uncached = _non_neg_int(usage.get("input_tokens"))
                if uncached is None:
                    continue
                created = _non_neg_int(usage.get("cache_creation_input_tokens"))
                if created is None:
                    created = 0
                read = _non_neg_int(usage.get("cache_read_input_tokens"))
                if read is None:
                    read = 0
                output = _non_neg_int(usage.get("output_tokens"))
                if output is None:
                    output = 0
                inp = uncached + created + read
                cached = read

                raw_sid = rec.get("sessionId")
                sid = str(raw_sid).lower() if isinstance(raw_sid, str) and raw_sid else parent_session_hint
                if target_native_id and sid != target_native_id:
                    continue
                chat = chats_by_native_id.get(sid) if sid else None
                chat_id = str(chat["id"]) if isinstance(chat, dict) and chat.get("id") else None
                if target_chat_id and (chat_id or "").lower() != target_chat_id:
                    continue
                pid = str(chat.get("projectID") or "") if isinstance(chat, dict) else ""
                if target_project_id and pid.lower() != target_project_id:
                    continue
                project = projects_by_id.get(pid.lower()) if pid else None

                msg_id = msg.get("id") if isinstance(msg.get("id"), str) and msg.get("id") else None
                req_id = rec.get("requestId") if isinstance(rec.get("requestId"), str) and rec.get("requestId") else None
                if msg_id or req_id:
                    dkey = (msg_id or "", req_id or "")
                else:
                    dkey = (real_file, line_no)

                agent_id = str(rec.get("agentId") or agent_stem or "unknown")[:80]
                model_name = str(msg.get("model") or "")[:120] or None
                prev = dedup.get(dkey)
                if prev is None:
                    dedup[dkey] = {
                        "ts": ts,
                        "input": inp,
                        "cached": cached,
                        "output": output,
                        "chat": chat,
                        "chat_id": chat_id,
                        "project_id": pid or None,
                        "project_name": project.get("name") if isinstance(project, dict) else None,
                        "agent_id": agent_id,
                        "model": model_name,
                    }
                else:
                    prev["input"] = max(prev["input"], inp)
                    prev["cached"] = max(prev["cached"], cached)
                    prev["output"] = max(prev["output"], output)
                    prev["ts"] = max(prev["ts"], ts)
                    if not prev["model"] and model_name:
                        prev["model"] = model_name

    # Aggregate deduplicated subagent API calls.
    per_subagent = {}
    records = list(dedup.values())
    for item in records:
        inp = item["input"]
        cached = min(item["cached"], inp)
        uncached = inp - cached
        out = item["output"]
        tot = inp + out
        summary["calls"] += 1
        summary["input_tokens"] += inp
        summary["cached_tokens"] += cached
        summary["uncached_tokens"] += uncached
        summary["output_tokens"] += out
        summary["total_tokens"] += tot

        skey = (item["chat_id"] or "(unattributed)", item["agent_id"])
        sb = per_subagent.get(skey)
        if sb is None:
            sb = {
                "subagent_id": item["agent_id"],
                "chat_id": item["chat_id"],
                "link": ("switchboard-chat:" + item["chat_id"]) if item["chat_id"] else None,
                "project": item["project_name"],
                "model": item["model"],
                "calls": 0,
                "input_tokens": 0,
                "cached_tokens": 0,
                "uncached_tokens": 0,
                "output_tokens": 0,
                "total_tokens": 0,
            }
            per_subagent[skey] = sb
        sb["calls"] += 1
        sb["input_tokens"] += inp
        sb["cached_tokens"] += cached
        sb["uncached_tokens"] += uncached
        sb["output_tokens"] += out
        sb["total_tokens"] += tot
        if not sb["model"] and item["model"]:
            sb["model"] = item["model"]

    top = sorted(per_subagent.values(), key=lambda x: x["total_tokens"], reverse=True)[:10]
    summary["top_subagents"] = top
    return summary, records


def _empty_coding_workers():
    return {
        "included": True, "runs": 0, "runs_without_tokens": 0, **_empty_totals(),
        "verification_status_counts": {}, "capped_runs": 0, "timed_out_runs": 0,
        "attribution_totals": {"worker_changed": 0, "unattributed_changed": 0, "preexisting_dirty": 0},
        "schema_rejections_by_reason": {}, "chats_with_rejection": 0, "chats_with_attempts": 0,
    }


def _coding_worker_rejections(root, chats_by_id, since_ts, until_ts, target_project_id, target_chat_id):
    """Refused `run_coding_worker` calls as `(lowercase chat ID, reason)`, and whether a cap cut the scan."""
    base = os.path.join(str(root), "coding-workers")
    if not os.path.isdir(base) or os.path.islink(base):
        return [], False
    base_real = os.path.realpath(base)
    candidates = []
    try:
        folders = os.listdir(base_real)
    except OSError:
        return [], False
    for folder in folders:
        path = os.path.join(base_real, folder, "rejections.jsonl")
        # A symlinked folder or file resolves to another path.
        if os.path.realpath(path) != path:
            continue
        try:
            info = os.lstat(path)
        except OSError:
            continue
        if stat.S_ISREG(info.st_mode) and (since_ts is None or info.st_mtime >= since_ts):
            candidates.append((info.st_mtime, path))
    candidates.sort(reverse=True)
    truncated = len(candidates) > MAX_REJECTION_FILES
    found = []
    for _, path in candidates[:MAX_REJECTION_FILES]:
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError:
            continue
        with os.fdopen(fd, "rb") as handle:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                continue
            if info.st_size > MAX_REJECTION_FILE_BYTES:
                truncated = True
                handle.seek(info.st_size - MAX_REJECTION_FILE_BYTES)  # The newest lines are last.
            try:
                lines = handle.read(MAX_REJECTION_FILE_BYTES).splitlines()
            except OSError:
                continue
        for line in lines:
            try:
                row = json.loads(line.decode("utf-8", "replace"))
            except ValueError:
                continue
            if not isinstance(row, dict):
                continue
            chat_id, reason, ts = row.get("chat_id"), row.get("reason"), _parse_iso_unix(row.get("timestamp"))
            if not isinstance(chat_id, str) or not isinstance(reason, str) or not REJECTION_REASON.fullmatch(reason) or ts is None:
                continue
            if (since_ts is not None and ts < since_ts) or (until_ts is not None and ts >= until_ts):
                continue
            chat = chats_by_id.get(chat_id.lower()) or {}
            if target_chat_id is not None and chat_id.lower() != target_chat_id:
                continue
            if target_project_id is not None and str(chat.get("projectID") or "").lower() != target_project_id:
                continue
            found.append((chat_id.lower(), reason))
    return found, truncated


def _coding_worker_runs(chats, projects_by_id, since_ts, until_ts, target_project_id, target_chat_id):
    """Coding worker runs kept in the app state, one record per worker ID."""
    common = _common()
    now = time.time()
    seen = set()
    records = []

    def moment(worker, key):
        value = worker.get(key)
        return value + common.REFERENCE_DATE if type(value) in (int, float) else None

    for chat in chats:
        if not isinstance(chat, dict) or not chat.get("id"):
            continue
        chat_id = str(chat["id"])
        pid = str(chat.get("projectID") or "")
        if target_chat_id is not None and chat_id.lower() != target_chat_id:
            continue
        if target_project_id is not None and pid.lower() != target_project_id:
            continue
        history = chat.get("codingWorkerHistory")
        for worker in [chat.get("codingWorker")] + (history if isinstance(history, list) else []):
            if not isinstance(worker, dict) or not worker.get("id") or worker["id"] in seen:
                continue
            seen.add(worker["id"])
            started, updated, finished = (moment(worker, key) for key in ("startedAt", "updatedAt", "finishedAt"))
            ts = next((value for value in (finished, updated, started) if value is not None), None)
            if ts is None or (since_ts is not None and ts < since_ts) or (until_ts is not None and ts >= until_ts):
                continue
            # The same rule as `CodingWorkerState.elapsedSeconds`.
            end = finished if finished is not None else (now if worker.get("status") == "running" else updated)
            counts = worker.get("tokens")
            has_tokens = isinstance(counts, dict) and any(
                _non_neg_int(counts.get(key)) is not None for key in ("input", "cached", "output"))
            if not has_tokens:
                counts = {}
            inp = _non_neg_int(counts.get("input")) or 0
            cached = min(_non_neg_int(counts.get("cached")) or 0, inp)
            out = _non_neg_int(counts.get("output")) or 0
            project = projects_by_id.get(pid.lower())
            records.append({
                "ts": ts,
                "worker": worker,
                "chat": chat,
                "chat_id": chat_id,
                "project_id": pid,
                "project_name": project.get("name") if project else None,
                "has_tokens": has_tokens,
                "usage": {
                    "turns": _non_neg_int(worker.get("currentTurn")) or 0,
                    "duration_seconds": round(max(0, end - started)) if None not in (started, end) else 0,
                    "input_tokens": inp,
                    "cached_tokens": cached,
                    "uncached_tokens": inp - cached,
                    "output_tokens": out,
                    "total_tokens": inp + out,
                },
            })
    return records


def usage_summary(ctx, arguments):
    common = _common()
    allowed_keys = {
        "since", "until", "project", "agent", "chat_id",
        "group_by", "sort_by", "include_claude_subagents", "include_coding_workers", "limit", "offset",
    }
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments")

    group_by = arguments.get("group_by", "chat")
    if group_by not in ("chat", "project", "agent", "day", "hour"):
        raise ValueError("group_by must be chat, project, agent, day, or hour")
    sort_by = arguments.get("sort_by", "tokens")
    if sort_by not in ("tokens", "turns", "duration", "time"):
        raise ValueError("sort_by must be tokens, turns, duration, or time")
    include_subagents = arguments.get("include_claude_subagents", False)
    if not isinstance(include_subagents, bool):
        raise ValueError("include_claude_subagents must be a boolean")
    include_workers = arguments.get("include_coding_workers", True)
    if not isinstance(include_workers, bool):
        raise ValueError("include_coding_workers must be a boolean")
    limit = arguments.get("limit", 15)
    if type(limit) is not int or not (1 <= limit <= 50):
        raise ValueError("limit must be an integer between 1 and 50")
    offset = arguments.get("offset", 0)
    if type(offset) is not int or offset < 0:
        raise ValueError("offset must be a non-negative integer")

    since_ts, until_ts = common.parse_window(arguments.get("since"), arguments.get("until"))

    project_raw = arguments.get("project")
    if project_raw is not None and (not isinstance(project_raw, str) or not project_raw.strip()):
        raise ValueError("project must be a non-empty string")
    agent_raw = arguments.get("agent")
    agent_filter = None
    if agent_raw is not None:
        if not isinstance(agent_raw, str) or not agent_raw.strip():
            raise ValueError("agent must be a non-empty string")
        agent_filter = common.normalize_agent_id(agent_raw)
    chat_raw = arguments.get("chat_id")
    if chat_raw is not None and (not isinstance(chat_raw, str) or not chat_raw.strip()):
        raise ValueError("chat_id must be a non-empty string")

    if include_subagents and chat_raw is None:
        effective_end = until_ts if until_ts is not None else time.time()
        if since_ts is None or (effective_end - since_ts) > MAX_SUBAGENT_WINDOW_SECONDS:
            raise ValueError(
                "include_claude_subagents requires chat_id or a time window <= 7 days"
            )

    try:
        app = ctx.load_app_state()
    except common.StoreError as exc:
        if exc.code == "missing":
            return {
                "status": "missing",
                "as_of": common.as_of_now(),
                "group_by": group_by,
                "sort_by": sort_by,
                "totals": _empty_totals(),
                "claude_subagents_excluded": not include_subagents,
                "partial_turns": 0,
                "turns_without_tokens": 0,
                "unattributed_turns": 0,
                "tokens_available_by_agent": {},
                "total_groups": 0,
                "groups": [],
                "next_offset": None,
                **({"coding_workers": _empty_coding_workers()} if include_workers else {}),
            }
        raise

    projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    chats = app.get("chats") if isinstance(app.get("chats"), list) else []
    projects_by_id = {str(p["id"]).lower(): p for p in projects if isinstance(p, dict) and p.get("id")}
    chats_by_id = {}
    chats_by_native = {}
    for ch in chats:
        if not isinstance(ch, dict) or not ch.get("id"):
            continue
        cid_low = str(ch["id"]).lower()
        chats_by_id[cid_low] = ch
        if cid_low.startswith("web:"):
            chats_by_id.setdefault(cid_low[4:], ch)
        elif cid_low.startswith("mobile:"):
            chats_by_id.setdefault(cid_low[7:], ch)
        ns = ch.get("nativeSession")
        if isinstance(ns, dict) and isinstance(ns.get("nativeID"), str) and ns["nativeID"]:
            chats_by_native[ns["nativeID"].lower()] = ch

    target_project_id = None
    if project_raw is not None:
        matched_proj = common.find_project(projects, project_raw, include_removed=True)
        target_project_id = str(matched_proj["id"]).lower()

    target_chat_id = None
    target_chat_canonical = None
    target_native_id = None
    if chat_raw is not None:
        norm_cid = common.normalize_chat_id(chat_raw).lower()
        matched_chat = chats_by_id.get(norm_cid) or chats_by_native.get(norm_cid)
        if matched_chat is not None:
            target_chat_canonical = str(matched_chat["id"])
            target_chat_id = target_chat_canonical.lower()
            ns = matched_chat.get("nativeSession")
            if isinstance(ns, dict) and isinstance(ns.get("nativeID"), str):
                target_native_id = ns["nativeID"].lower()
        else:
            target_chat_canonical = common.normalize_chat_id(chat_raw)
            target_chat_id = norm_cid

    db_path = ctx.metadata_path()
    db = ctx.connect_ro(db_path, label="metadata.sqlite")
    try:
        if target_chat_canonical is not None:
            timing_rows = db.execute("SELECT key, value FROM state WHERE key = ?", ["timing:" + target_chat_canonical]).fetchall()
            if not timing_rows:
                # Fallback scan in case key casing differs.
                timing_rows = [
                    r for r in db.execute("SELECT key, value FROM state WHERE key >= 'timing:' AND key < 'timing;'").fetchall()
                    if r["key"][7:].lower() == target_chat_id
                ]
            usage_rows = db.execute("SELECT key, value FROM state WHERE key = ?", ["usage:" + target_chat_canonical]).fetchall()
        else:
            # Binary B-tree range scans over PRIMARY KEY `state(key)`.
            timing_rows = db.execute("SELECT key, value FROM state WHERE key >= 'timing:' AND key < 'timing;'").fetchall()
            usage_rows = db.execute("SELECT key, value FROM state WHERE key >= 'usage:' AND key < 'usage;'").fetchall()
    except sqlite3.Error as exc:
        ctx.drop_connection(db_path)
        raise common.classify_sqlite_error(exc, db_path, label="metadata.sqlite") from None

    usage_by_chat = {}
    for row in usage_rows:
        cid = row["key"][6:]
        try:
            val = json.loads(row["value"])
            if isinstance(val, dict):
                usage_by_chat[cid.lower()] = val
        except (ValueError, TypeError):
            continue

    totals = _empty_totals()
    partial_turns = 0
    turns_without_tokens = 0
    unattributed_turns = 0
    tokens_available_by_agent = {}
    groups = {}

    def ensure_group(gkey, meta):
        grp = groups.get(gkey)
        if grp is None:
            grp = {
                **meta,
                "turns": 0,
                "duration_seconds": 0.0,
                "input_tokens": 0,
                "cached_tokens": 0,
                "uncached_tokens": 0,
                "output_tokens": 0,
                "total_tokens": 0,
                "_last_ts": 0.0,
                "_chats": set(),
            }
            groups[gkey] = grp
        return grp

    def group_key_and_meta(chat, chat_id_str, pid, proj_name, agent_id, ts):
        if group_by == "chat":
            return chat_id_str.lower(), {
                "chat_id": chat_id_str,
                "link": "switchboard-chat:" + chat_id_str,
                "title": chat.get("title") if isinstance(chat, dict) else None,
                "project_id": pid or None,
                "project": proj_name,
                "agent": agent_id,
                "model": chat.get("model") if isinstance(chat, dict) else None,
            }
        if group_by == "project":
            return (pid or "(unattributed)").lower(), {
                "project_id": pid or None,
                "project": proj_name or "(unattributed)",
            }
        if group_by == "agent":
            return (agent_id or "unknown").lower(), {"agent": agent_id or "unknown"}
        if group_by == "day":
            d = _local_bucket_day(ts)
            return d, {"day": d}
        h = _local_bucket_hour(ts)
        return h, {"hour": h}

    for row in timing_rows:
        chat_id_str = row["key"][7:]
        try:
            timings = json.loads(row["value"])
        except (ValueError, TypeError):
            continue
        if not isinstance(timings, dict):
            continue
        chat = chats_by_id.get(chat_id_str.lower())
        pid = str(chat.get("projectID") or "") if isinstance(chat, dict) else ""
        project = projects_by_id.get(pid.lower()) if pid else None
        proj_name = project.get("name") if isinstance(project, dict) else None
        ns = chat.get("nativeSession") if isinstance(chat, dict) else None
        conn_obj = ns.get("connection") if isinstance(ns, dict) else None
        agent_id = str(conn_obj.get("agent") or "unknown") if isinstance(conn_obj, dict) else "unknown"

        if target_project_id is not None and pid.lower() != target_project_id:
            continue
        if agent_filter is not None and agent_id.lower() != agent_filter:
            continue
        if target_chat_id is not None and chat_id_str.lower() != target_chat_id:
            continue

        for turn_val in timings.values():
            if not isinstance(turn_val, dict):
                continue
            raw_completed = turn_val.get("completedAt")
            raw_started = turn_val.get("startedAt")
            raw_ts = raw_completed if isinstance(raw_completed, (int, float)) else (
                raw_started if isinstance(raw_started, (int, float)) else None
            )
            if raw_ts is None:
                continue
            ts = raw_ts + common.REFERENCE_DATE
            if since_ts is not None and ts < since_ts:
                continue
            if until_ts is not None and ts >= until_ts:
                continue

            if chat is None:
                unattributed_turns += 1

            dur = turn_val.get("durationSeconds")
            if isinstance(dur, (int, float)) and dur >= 0:
                duration = float(dur)
            elif isinstance(raw_completed, (int, float)) and isinstance(raw_started, (int, float)) and raw_completed >= raw_started:
                duration = float(raw_completed - raw_started)
            else:
                duration = 0.0

            tok_obj = turn_val.get("tokens")
            counts = tok_obj.get("counts") if isinstance(tok_obj, dict) else None
            if isinstance(counts, dict) and any(_non_neg_int(counts.get(k)) is not None for k in ("input", "cached", "output")):
                inp = _non_neg_int(counts.get("input")) or 0
                cached = min(_non_neg_int(counts.get("cached")) or 0, inp)
                uncached = inp - cached
                out = _non_neg_int(counts.get("output")) or 0
                tot = inp + out
                if tok_obj.get("isPartial") is True:
                    partial_turns += 1
                tokens_available_by_agent[agent_id] = True
            else:
                inp = cached = uncached = out = tot = 0
                turns_without_tokens += 1
                tokens_available_by_agent.setdefault(agent_id, False)

            totals["turns"] += 1
            totals["duration_seconds"] += duration
            totals["input_tokens"] += inp
            totals["cached_tokens"] += cached
            totals["uncached_tokens"] += uncached
            totals["output_tokens"] += out
            totals["total_tokens"] += tot

            gkey, meta = group_key_and_meta(chat, chat_id_str, pid, proj_name, agent_id, ts)
            grp = ensure_group(gkey, meta)
            grp["turns"] += 1
            grp["duration_seconds"] += duration
            grp["input_tokens"] += inp
            grp["cached_tokens"] += cached
            grp["uncached_tokens"] += uncached
            grp["output_tokens"] += out
            grp["total_tokens"] += tot
            grp["_last_ts"] = max(grp["_last_ts"], ts)
            grp["_chats"].add(chat_id_str.lower())

    subagent_summary = None
    if include_subagents and (agent_filter is None or agent_filter == "claude-code"):
        subagent_summary, sub_records = _scan_claude_subagents(
            ctx.root,
            since_ts,
            until_ts,
            chats_by_native,
            projects_by_id,
            target_project_id,
            target_chat_id,
            target_native_id,
        )
        for rec in sub_records:
            inp = rec["input"]
            cached = min(rec["cached"], inp)
            uncached = inp - cached
            out = rec["output"]
            tot = inp + out
            totals["input_tokens"] += inp
            totals["cached_tokens"] += cached
            totals["uncached_tokens"] += uncached
            totals["output_tokens"] += out
            totals["total_tokens"] += tot
            tokens_available_by_agent["claude-code"] = True

            cid_str = rec["chat_id"] or "(unattributed)"
            gkey, meta = group_key_and_meta(
                rec["chat"], cid_str, rec["project_id"], rec["project_name"], "claude-code", rec["ts"]
            )
            grp = ensure_group(gkey, meta)
            grp["input_tokens"] += inp
            grp["cached_tokens"] += cached
            grp["uncached_tokens"] += uncached
            grp["output_tokens"] += out
            grp["total_tokens"] += tot
            grp["subagent_calls"] = grp.get("subagent_calls", 0) + 1
            grp["subagent_tokens"] = grp.get("subagent_tokens", 0) + tot
            grp["_last_ts"] = max(grp["_last_ts"], rec["ts"])
            if rec["chat_id"]:
                grp["_chats"].add(rec["chat_id"].lower())

    worker_summary = None
    if include_workers:
        worker_summary = _empty_coding_workers()
        worker_runs, rejections = [], []
        if agent_filter in (None, "claude-code"):
            worker_runs = _coding_worker_runs(chats, projects_by_id, since_ts, until_ts, target_project_id, target_chat_id)
            rejections, truncated = _coding_worker_rejections(
                ctx.root, chats_by_id, since_ts, until_ts, target_project_id, target_chat_id)
            if truncated:
                worker_summary["rejections_truncated"] = True
        by_reason = worker_summary["schema_rejections_by_reason"]
        for _, reason in rejections:
            by_reason[reason] = by_reason.get(reason, 0) + 1
        rejected_chats = {chat_id for chat_id, _ in rejections}
        worker_summary["chats_with_rejection"] = len(rejected_chats)
        worker_summary["chats_with_attempts"] = len(rejected_chats | {run["chat_id"].lower() for run in worker_runs})
        for run in worker_runs:
            usage = run["usage"]
            worker_summary["runs"] += 1
            for key, value in usage.items():
                worker_summary[key] += value
            if run["has_tokens"]:
                tokens_available_by_agent["claude-code"] = True
            else:
                worker_summary["runs_without_tokens"] += 1
            worker = run["worker"]
            verification = worker.get("verificationStatus")
            if isinstance(verification, str):
                # The app also reads a status it does not know as `not_run`.
                verification = verification if verification in CODING_WORKER_VERIFICATION_STATUSES else "not_run"
                counts = worker_summary["verification_status_counts"]
                counts[verification] = counts.get(verification, 0) + 1
            worker_summary["capped_runs"] += worker.get("hitTurnCap") is True or worker.get("status") == "max_turns"
            worker_summary["timed_out_runs"] += worker.get("status") == "timed_out"
            for total, key in (("worker_changed", "workerChangedCount"), ("unattributed_changed", "unattributedChangedCount"),
                               ("preexisting_dirty", "preexistingDirtyCount")):
                worker_summary["attribution_totals"][total] += _non_neg_int(worker.get(key)) or 0

            # A chat keeps its own agent; only the agent grouping books the run under Claude Code.
            ns = run["chat"].get("nativeSession")
            conn_obj = ns.get("connection") if isinstance(ns, dict) else None
            chat_agent = str(conn_obj.get("agent") or "unknown") if isinstance(conn_obj, dict) else "unknown"
            gkey, meta = group_key_and_meta(
                run["chat"], run["chat_id"], run["project_id"], run["project_name"],
                "claude-code" if group_by == "agent" else chat_agent, run["ts"]
            )
            grp = ensure_group(gkey, meta)
            # Turns and duration of the run stay in `coding_workers`: the parent chat's own counts must not mix with them.
            for key in ("input_tokens", "cached_tokens", "uncached_tokens", "output_tokens", "total_tokens"):
                totals[key] += usage[key]
                grp[key] += usage[key]
            grp["coding_worker_runs"] = grp.get("coding_worker_runs", 0) + 1
            grp["coding_worker_tokens"] = grp.get("coding_worker_tokens", 0) + usage["total_tokens"]
            grp["_last_ts"] = max(grp["_last_ts"], run["ts"])
            grp["_chats"].add(run["chat_id"].lower())
        if offset == 0:
            top = sorted(worker_runs, key=lambda run: (run["usage"]["total_tokens"], run["ts"]), reverse=True)
            worker_summary["top_runs"] = [{
                "worker_id": run["worker"]["id"],
                "chat_id": run["chat_id"],
                "link": "switchboard-chat:" + run["chat_id"],
                "project": run["project_name"],
                "model": run["worker"].get("model"),
                "status": run["worker"].get("status"),
                "goal": str(run["worker"].get("goal") or "")[:MAX_CODING_WORKER_GOAL_CHARS],
                "last_activity": common.local_iso(run["ts"]),
                "turns": run["usage"]["turns"],
                "duration_seconds": run["usage"]["duration_seconds"],
                "total_tokens": run["usage"]["total_tokens"] if run["has_tokens"] else None,
            } for run in top[:MAX_TOP_CODING_WORKERS]]

    totals["duration_seconds"] = round(totals["duration_seconds"])
    group_list = []
    for grp in groups.values():
        last_ts = grp.pop("_last_ts")
        chat_set = grp.pop("_chats")
        grp["duration_seconds"] = round(grp["duration_seconds"])
        grp["last_activity"] = common.local_iso(last_ts) if last_ts else None
        if group_by != "chat":
            grp["chats_count"] = len(chat_set)
        else:
            usnap = usage_by_chat.get((grp.get("chat_id") or "").lower())
            if isinstance(usnap, dict) and usnap.get("last") is not None:
                grp["last_context_tokens"] = usnap.get("last")
                if usnap.get("window") is not None:
                    grp["context_window"] = usnap.get("window")
        grp["_sort_ts"] = last_ts
        group_list.append(grp)

    sort_key_map = {
        "tokens": lambda g: (g["total_tokens"], g["turns"], g["_sort_ts"]),
        "turns": lambda g: (g["turns"], g["total_tokens"], g["_sort_ts"]),
        "duration": lambda g: (g["duration_seconds"], g["total_tokens"], g["_sort_ts"]),
        "time": lambda g: (g["_sort_ts"], g["total_tokens"]),
    }
    group_list.sort(key=sort_key_map[sort_by], reverse=True)
    for grp in group_list:
        grp.pop("_sort_ts", None)

    total_groups = len(group_list)
    page = group_list[offset:offset + limit]
    result = {
        "status": "ok",
        "as_of": common.as_of_now(),
        "group_by": group_by,
        "sort_by": sort_by,
        "window": {
            "since": common.local_iso(since_ts) if since_ts is not None else None,
            "until": common.local_iso(until_ts) if until_ts is not None else None,
        },
        "totals": totals,
        "claude_subagents_excluded": not include_subagents,
        "partial_turns": partial_turns,
        "turns_without_tokens": turns_without_tokens,
        "unattributed_turns": unattributed_turns,
        "tokens_available_by_agent": tokens_available_by_agent,
        "total_groups": total_groups,
        "groups": page,
        "next_offset": offset + len(page) if offset + len(page) < total_groups else None,
        "note": (
            "Context snapshots (`usage:`) flush with ~2 s debounce; `cached_tokens` is a subset of `input_tokens` (`uncached = input - cached`). "
            + ("Claude subagent transcripts are excluded; pass include_claude_subagents=true for windows <= 7 days or a single chat_id."
               if not include_subagents else "Includes deduplicated Claude subagent JSONL calls.")
            + (" Token totals include coding worker runs; their turns and duration are only in `coding_workers`. "
               "Each chat keeps its latest 13 runs." if include_workers else " Coding worker runs are excluded.")
        ),
    }
    if subagent_summary is not None:
        if offset > 0:
            subagent_summary.pop("top_subagents", None)
        result["claude_subagents"] = subagent_summary
    if worker_summary is not None:
        result["coding_workers"] = worker_summary
    result = common.sanitize_output(result)
    budget = common.effective_budget(ctx.max_observation_bytes)
    if budget is not None:
        def _on_drop(res, _dropped):
            res["next_offset"] = offset + len(res["groups"]) if offset + len(res["groups"]) < total_groups else None
        common.shape_utf8_budget(result, budget, list_key="groups", drop_from="end", on_drop=_on_drop)
    return result
