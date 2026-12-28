"""Read-only UI action and UX friction query tool (`query_ui_actions`) for Switchboard.

Gated by `--app-state`. Reads `ui-actions.sqlite` (`events` table) in read-only mode to support
on-demand workflow, timing, and UX friction analysis across Mac and Web.
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import os
import sqlite3
from collections import Counter, defaultdict
from datetime import datetime, timezone


_COMMON_MODULE = None
FLOW_GAP_SECONDS = 300.0  # Split a session into a new flow after 5 minutes of inactivity.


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


def _load_projects_map(ctx):
    common = _common()
    try:
        app = ctx.load_app_state()
    except common.StoreError:
        return [], {}
    projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    by_id = {str(p["id"]).lower(): p for p in projects if isinstance(p, dict) and p.get("id")}
    return projects, by_id


def _optional_str(arguments, key):
    val = arguments.get(key)
    if val is None:
        return None
    if not isinstance(val, str) or not val.strip():
        raise ValueError(f"{key} must be a non-empty string")
    return val.strip()


def _format_ts(ts):
    return datetime.fromtimestamp(ts, tz=timezone.utc).astimezone().isoformat(timespec="milliseconds")


def _build_where(since_ts, until_ts, surface, screen, element_id, category, friction_signal, friction_only, session_id, target_project_id):
    clauses = []
    params = []
    if since_ts is not None:
        clauses.append("date >= ?")
        params.append(since_ts)
    if until_ts is not None:
        clauses.append("date < ?")
        params.append(until_ts)
    if surface is not None:
        clauses.append("surface = ?")
        params.append(surface)
    if screen is not None:
        clauses.append("screen = ?")
        params.append(screen)
    if element_id is not None:
        clauses.append("element_id = ?")
        params.append(element_id)
    if category is not None:
        clauses.append("category = ?")
        params.append(category)
    if friction_signal is not None:
        clauses.append("friction_signal = ?")
        params.append(friction_signal)
    if friction_only:
        clauses.append("friction_signal IS NOT NULL")
    if session_id is not None:
        clauses.append("session_id = ?")
        params.append(session_id)
    if target_project_id is not None:
        clauses.append("LOWER(project) = ?")
        params.append(target_project_id)
    where = (" WHERE " + " AND ".join(clauses)) if clauses else ""
    return where, params


def query_ui_actions(ctx, arguments):
    common = _common()
    allowed_keys = {
        "mode", "since", "until", "surface", "screen", "element_id", "category",
        "friction_signal", "friction_only", "session_id", "project", "limit", "offset",
    }
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments")

    mode = arguments.get("mode", "summary")
    if mode not in ("events", "summary", "flows"):
        raise ValueError("mode must be events, summary, or flows")

    surface = _optional_str(arguments, "surface")
    if surface is not None and surface not in ("mac", "web"):
        raise ValueError("surface must be mac or web")

    friction_only = arguments.get("friction_only", False)
    if not isinstance(friction_only, bool):
        raise ValueError("friction_only must be a boolean")

    limit = arguments.get("limit", 30)
    if type(limit) is not int or not (1 <= limit <= 100):
        raise ValueError("limit must be an integer between 1 and 100")
    offset = arguments.get("offset", 0)
    if type(offset) is not int or offset < 0:
        raise ValueError("offset must be a non-negative integer")

    since_ts, until_ts = common.parse_window(arguments.get("since"), arguments.get("until"))
    screen = _optional_str(arguments, "screen")
    element_id = _optional_str(arguments, "element_id")
    category = _optional_str(arguments, "category")
    friction_signal = _optional_str(arguments, "friction_signal")
    session_id = _optional_str(arguments, "session_id")
    project_raw = _optional_str(arguments, "project")

    projects, projects_by_id = _load_projects_map(ctx)
    target_project_id = None
    if project_raw is not None:
        if common.UUID.fullmatch(project_raw):
            target_project_id = project_raw.lower()
        else:
            matched_proj = common.find_project(projects, project_raw, include_removed=True)
            target_project_id = str(matched_proj["id"]).lower()

    db_path = os.path.join(str(ctx.root), "ui-actions.sqlite")
    if not os.path.exists(db_path):
        if mode == "summary":
            return {
                "mode": "summary",
                "total_events": 0,
                "unique_sessions": 0,
                "friction_events": 0,
                "by_surface": {},
                "by_category": {},
                "by_screen": [],
                "by_element": [],
                "by_friction": [],
            }
        if mode == "flows":
            return {"mode": "flows", "total": 0, "flows": []}
        return {"mode": "events", "total": 0, "events": []}

    where, params = _build_where(
        since_ts, until_ts, surface, screen, element_id, category,
        friction_signal, friction_only, session_id, target_project_id,
    )

    try:
        db = ctx.connect_ro(db_path, label="ui-actions.sqlite")
        tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if "events" not in tables:
            raise common.StoreError("corrupt", "ui-actions.sqlite is missing table 'events'")

        if mode == "events":
            total = db.execute(f"SELECT COUNT(*) FROM events{where}", params).fetchone()[0]
            rows = db.execute(
                f"SELECT date, surface, session_id, screen, element_id, action, category, "
                f"friction_signal, project, chat, target_id, outcome, duration_ms "
                f"FROM events{where} ORDER BY date DESC, id DESC LIMIT ? OFFSET ?",
                params + [limit, offset],
            ).fetchall()
            events = []
            for row in rows:
                proj_id = row[8]
                proj_name = projects_by_id.get(proj_id.lower(), {}).get("name") if proj_id else None
                item = {
                    "at": _format_ts(row[0]),
                    "surface": row[1],
                    "session_id": row[2],
                    "screen": row[3],
                    "element_id": row[4],
                    "action": row[5],
                    "category": row[6],
                }
                if row[7] is not None:
                    item["friction_signal"] = row[7]
                if proj_id is not None:
                    item["project_id"] = proj_id
                if proj_name is not None:
                    item["project_name"] = proj_name
                if row[9] is not None:
                    item["chat_id"] = row[9]
                if row[10] is not None:
                    item["target_id"] = row[10]
                if row[11] is not None:
                    item["outcome"] = row[11]
                if row[12] is not None:
                    item["duration_ms"] = row[12]
                events.append(item)
            return {"mode": "events", "total": total, "events": events}

        if mode == "summary":
            totals = db.execute(
                f"SELECT COUNT(*), COUNT(DISTINCT session_id), "
                f"SUM(CASE WHEN friction_signal IS NOT NULL THEN 1 ELSE 0 END) "
                f"FROM events{where}",
                params,
            ).fetchone()
            total_events = int(totals[0] or 0)
            unique_sessions = int(totals[1] or 0)
            friction_events = int(totals[2] or 0)

            by_surface = {
                row[0]: row[1]
                for row in db.execute(f"SELECT surface, COUNT(*) FROM events{where} GROUP BY surface", params).fetchall()
            }
            by_category = {
                row[0]: row[1]
                for row in db.execute(f"SELECT category, COUNT(*) FROM events{where} GROUP BY category", params).fetchall()
            }
            by_screen = [
                {"screen": row[0], "count": row[1]}
                for row in db.execute(
                    f"SELECT screen, COUNT(*) AS c FROM events{where} GROUP BY screen ORDER BY c DESC LIMIT ?",
                    params + [limit],
                ).fetchall()
            ]
            by_element = [
                {
                    "element_id": row[0],
                    "count": row[1],
                    **({"avg_duration_ms": int(round(row[2]))} if row[2] is not None else {}),
                }
                for row in db.execute(
                    f"SELECT element_id, COUNT(*) AS c, AVG(duration_ms) FROM events{where} "
                    f"GROUP BY element_id ORDER BY c DESC LIMIT ?",
                    params + [limit],
                ).fetchall()
            ]
            friction_where = (where + " AND friction_signal IS NOT NULL") if where else " WHERE friction_signal IS NOT NULL"
            by_friction = [
                {"friction_signal": row[0], "count": row[1]}
                for row in db.execute(
                    f"SELECT friction_signal, COUNT(*) AS c FROM events{friction_where} "
                    f"GROUP BY friction_signal ORDER BY c DESC LIMIT ?",
                    params + [limit],
                ).fetchall()
            ]
            return {
                "mode": "summary",
                "total_events": total_events,
                "unique_sessions": unique_sessions,
                "friction_events": friction_events,
                "by_surface": by_surface,
                "by_category": by_category,
                "by_screen": by_screen,
                "by_element": by_element,
                "by_friction": by_friction,
            }

        # mode == "flows": reconstruct multi-step user flows per session, split by FLOW_GAP_SECONDS.
        rows = db.execute(
            f"SELECT date, surface, session_id, screen, element_id, action, category, "
            f"friction_signal, target_id, outcome, duration_ms "
            f"FROM events{where} ORDER BY session_id ASC, date ASC, id ASC LIMIT 5000",
            params,
        ).fetchall()

        flows = []
        current = None
        last_ts = None
        for row in rows:
            ts, surf, sess, scr, elem, act, cat, fric, target, outcome, dur = row
            if current is None or current["session_id"] != sess or (last_ts is not None and ts - last_ts > FLOW_GAP_SECONDS):
                if current is not None:
                    flows.append(current)
                current = {
                    "session_id": sess,
                    "surface": surf,
                    "_start_ts": ts,
                    "_end_ts": ts,
                    "friction_counts": Counter(),
                    "steps": [],
                }
            current["_end_ts"] = ts
            if fric is not None:
                current["friction_counts"][fric] += 1
            step = {
                "at": _format_ts(ts),
                "screen": scr,
                "element_id": elem,
                "action": act,
            }
            if dur is not None:
                step["duration_ms"] = dur
            if fric is not None:
                step["friction_signal"] = fric
            if target is not None:
                step["target_id"] = target
            if outcome is not None:
                step["outcome"] = outcome
            current["steps"].append(step)
            last_ts = ts
        if current is not None:
            flows.append(current)

        flows.sort(key=lambda f: f["_end_ts"], reverse=True)
        total_flows = len(flows)
        page = flows[offset: offset + limit]
        formatted = []
        for f in page:
            formatted.append({
                "session_id": f["session_id"],
                "surface": f["surface"],
                "started_at": _format_ts(f["_start_ts"]),
                "ended_at": _format_ts(f["_end_ts"]),
                "duration_ms": int(round(max(0.0, (f["_end_ts"] - f["_start_ts"]) * 1000.0))),
                "step_count": len(f["steps"]),
                "friction_signals": dict(f["friction_counts"]),
                "steps": f["steps"],
            })
        return {"mode": "flows", "total": total_flows, "flows": formatted}
    except sqlite3.Error as exc:
        raise common.classify_sqlite_error(exc, db_path, label="ui-actions.sqlite") from None
