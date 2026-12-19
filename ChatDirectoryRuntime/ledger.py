"""Read-only capability ledger query tool (`query_capability_ledger`) for Switchboard.

Gated by `--app-state`. Reads `capability-ledger.sqlite` (`decisions` and `daily` tables)
with `PRAGMA table_info(decisions)` schema compatibility checks.
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import os
import sqlite3
from datetime import datetime, timezone


_COMMON_MODULE = None
OPTIONAL_DECISION_COLUMNS = ("request_id", "source", "stage", "outcome", "rule_id", "reason")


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
        raise RuntimeError("Runtime module _common.py is unavailable / Модуль _common.py недоступен")
    module = importlib.util.module_from_spec(spec)
    sys.modules["_swb_chatdir__common"] = module
    try:
        spec.loader.exec_module(module)
    except Exception as exc:
        sys.modules.pop("_swb_chatdir__common", None)
        raise RuntimeError(f"Failed to load _common.py: {exc} / Ошибка загрузки _common.py: {exc}") from None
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
        raise ValueError(f"{key} must be a non-empty string / {key} должен быть непустой строкой")
    return val.strip()


def _agent_filter_clause(column, raw_agent):
    common = _common()
    canonical = common.normalize_agent_id(raw_agent)
    low = raw_agent.strip().lower()
    variants = sorted({v for v in (canonical, low) if v})
    if canonical == "claude-code":
        variants = sorted(set(variants) | {"claude"})
    placeholders = ", ".join("?" for _ in variants)
    return f"LOWER({column}) IN ({placeholders})", variants


def query_capability_ledger(ctx, arguments):
    common = _common()
    allowed_keys = {
        "mode", "since", "until", "project", "chat_id", "role", "agent",
        "tool", "capability", "decision", "only_non_allowed", "reason", "limit", "offset",
    }
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")

    mode = arguments.get("mode", "events")
    if mode not in ("events", "summary", "daily"):
        raise ValueError("mode must be events, summary, or daily / mode должен быть events, summary или daily")

    only_non_allowed = arguments.get("only_non_allowed", False)
    if not isinstance(only_non_allowed, bool):
        raise ValueError("only_non_allowed must be a boolean / only_non_allowed должен быть boolean")
    limit = arguments.get("limit", 30)
    if type(limit) is not int or not (1 <= limit <= 100):
        raise ValueError("limit must be an integer between 1 and 100 / limit должен быть целым от 1 до 100")
    offset = arguments.get("offset", 0)
    if type(offset) is not int or offset < 0:
        raise ValueError("offset must be a non-negative integer / offset должен быть неотрицательным целым числом")

    since_ts, until_ts = common.parse_window(arguments.get("since"), arguments.get("until"))
    project_raw = _optional_str(arguments, "project")
    chat_raw = _optional_str(arguments, "chat_id")
    role_filter = _optional_str(arguments, "role")
    agent_raw = _optional_str(arguments, "agent")
    tool_filter = _optional_str(arguments, "tool")
    capability_filter = _optional_str(arguments, "capability")
    decision_filter = _optional_str(arguments, "decision")
    reason_filter = _optional_str(arguments, "reason")

    if mode == "daily" and any(x is not None for x in (chat_raw, tool_filter, reason_filter)):
        raise ValueError(
            "chat_id, tool, and reason filters are only supported in events/summary modes / "
            "Фильтры chat_id, tool и reason доступны только в режимах events и summary"
        )

    projects, projects_by_id = _load_projects_map(ctx)
    target_project_id = None
    if project_raw is not None:
        if common.UUID.fullmatch(project_raw):
            target_project_id = project_raw.lower()
        else:
            matched_proj = common.find_project(projects, project_raw, include_removed=True)
            target_project_id = str(matched_proj["id"]).lower()

    ledger_path = os.path.join(str(ctx.root), "capability-ledger.sqlite")
    list_key = {"events": "events", "summary": "groups", "daily": "rows"}[mode]
    try:
        db = ctx.connect_ro(ledger_path, label="capability-ledger.sqlite")
    except common.StoreError as exc:
        if exc.code == "missing":
            return {
                "status": "missing",
                "as_of": common.as_of_now(),
                "mode": mode,
                list_key: [],
                "next_offset": None,
            }
        raise

    try:
        if mode == "daily":
            daily_cols = {row[1] for row in db.execute("PRAGMA table_info(daily)").fetchall()}
            if not daily_cols:
                raise common.StoreError("corrupt", "capability-ledger.sqlite is missing table 'daily' / В журнале отсутствует таблица daily")
            filters, values = [], []
            if since_ts is not None:
                since_day = datetime.fromtimestamp(since_ts, timezone.utc).astimezone().strftime("%Y-%m-%d")
                filters.append("day >= ?")
                values.append(since_day)
            if until_ts is not None:
                # until_ts is exclusive; subtract 1s to obtain inclusive local date bound.
                until_day = datetime.fromtimestamp(until_ts - 1, timezone.utc).astimezone().strftime("%Y-%m-%d")
                filters.append("day <= ?")
                values.append(until_day)
            if target_project_id is not None:
                filters.append("LOWER(project) = ?")
                values.append(target_project_id)
            if role_filter is not None:
                filters.append("LOWER(role) = LOWER(?)")
                values.append(role_filter)
            if agent_raw is not None:
                clause, vals = _agent_filter_clause("agent", agent_raw)
                filters.append(clause)
                values.extend(vals)
            if capability_filter is not None:
                filters.append("LOWER(capability) = LOWER(?)")
                values.append(capability_filter)
            if decision_filter is not None:
                filters.append("LOWER(decision) = LOWER(?)")
                values.append(decision_filter)
            if only_non_allowed:
                filters.append("decision NOT IN ('used', 'allowed')")
            where = (" WHERE " + " AND ".join(filters)) if filters else ""
            agg = db.execute("SELECT COUNT(*) AS cnt, COALESCE(SUM(count), 0) AS total_count FROM daily" + where, values).fetchone()
            total_rows = agg["cnt"]
            total_count = agg["total_count"]
            db_rows = db.execute(
                "SELECT day, project, role, agent, capability, decision, count FROM daily"
                + where + " ORDER BY day DESC, count DESC LIMIT ? OFFSET ?",
                values + [limit, offset],
            ).fetchall()
            items = []
            for r in db_rows:
                pid = r["project"] or None
                proj = projects_by_id.get(pid.lower()) if pid else None
                items.append({
                    "day": r["day"],
                    "project_id": pid,
                    "project": proj.get("name") if isinstance(proj, dict) else None,
                    "role": r["role"],
                    "agent": r["agent"],
                    "capability": r["capability"],
                    "decision": r["decision"],
                    "count": r["count"],
                })
            result = {
                "status": "ok",
                "as_of": common.as_of_now(),
                "mode": "daily",
                "total_count": total_count,
                "total_rows": total_rows,
                "rows": items,
                "next_offset": offset + len(items) if offset + len(items) < total_rows else None,
            }
        else:
            columns = {row[1] for row in db.execute("PRAGMA table_info(decisions)").fetchall()}
            if not columns:
                raise common.StoreError("corrupt", "capability-ledger.sqlite is missing table 'decisions' / В журнале отсутствует таблица decisions")
            if reason_filter is not None and "reason" not in columns:
                raise common.StoreError(
                    "unsupported_schema_column",
                    "unsupported_schema_column: column 'reason' is not present in this older capability-ledger.sqlite / "
                    "unsupported_schema_column: колонка 'reason' отсутствует в старой схеме capability-ledger.sqlite",
                )
            filters, values = [], []
            if since_ts is not None:
                filters.append("date >= ?")
                values.append(since_ts)
            if until_ts is not None:
                filters.append("date < ?")
                values.append(until_ts)
            if target_project_id is not None:
                filters.append("LOWER(project) = ?")
                values.append(target_project_id)
            if chat_raw is not None:
                norm_chat = common.normalize_chat_id(chat_raw)
                filters.append("LOWER(chat) = LOWER(?)")
                values.append(norm_chat)
            if role_filter is not None:
                filters.append("LOWER(role) = LOWER(?)")
                values.append(role_filter)
            if agent_raw is not None:
                clause, vals = _agent_filter_clause("agent", agent_raw)
                filters.append(clause)
                values.extend(vals)
            if tool_filter is not None:
                filters.append("LOWER(tool) = LOWER(?)")
                values.append(tool_filter)
            if capability_filter is not None:
                filters.append("LOWER(capability) = LOWER(?)")
                values.append(capability_filter)
            if decision_filter is not None:
                filters.append("LOWER(decision) = LOWER(?)")
                values.append(decision_filter)
            if only_non_allowed:
                filters.append("decision NOT IN ('used', 'allowed')")
            if reason_filter is not None:
                filters.append("LOWER(reason) = LOWER(?)")
                values.append(reason_filter)
            where = (" WHERE " + " AND ".join(filters)) if filters else ""

            if mode == "events":
                total_events = db.execute("SELECT COUNT(*) FROM decisions" + where, values).fetchone()[0]
                select_cols = [
                    "id", "date", "chat", "run", "project", "role", "agent",
                    "tool", "capability", "target", "decision", "turn", "audit",
                ]
                present_optional = [c for c in OPTIONAL_DECISION_COLUMNS if c in columns]
                select_sql = ", ".join(select_cols + present_optional)
                db_rows = db.execute(
                    f"SELECT {select_sql} FROM decisions" + where + " ORDER BY id DESC LIMIT ? OFFSET ?",
                    values + [limit, offset],
                ).fetchall()
                items = []
                for r in db_rows:
                    pid = r["project"] or None
                    proj = projects_by_id.get(pid.lower()) if pid else None
                    entry = {
                        "id": str(r["id"]),
                        "time": common.local_iso(r["date"]),
                        "chat_id": r["chat"],
                        "run_id": r["run"],
                        "project_id": pid,
                        "project": proj.get("name") if isinstance(proj, dict) else None,
                        "role": r["role"],
                        "agent": r["agent"],
                        "tool": r["tool"],
                        "capability": r["capability"],
                        "decision": r["decision"],
                        "turn": r["turn"],
                        "audit": bool(r["audit"]),
                        "target": common.short(r["target"], 400) if r["target"] is not None else None,
                    }
                    for col in present_optional:
                        if r[col] is not None:
                            entry[col] = r[col]
                    items.append(entry)
                result = {
                    "status": "ok",
                    "as_of": common.as_of_now(),
                    "mode": "events",
                    "untrusted_data": True,
                    "total_events": total_events,
                    "events": items,
                    "next_offset": offset + len(items) if offset + len(items) < total_events else None,
                }
            else:
                has_reason = "reason" in columns
                reason_expr = "reason" if has_reason else "NULL AS reason"
                group_cols = "project, role, agent, tool, capability, decision" + (", reason" if has_reason else "")
                total_decisions = db.execute("SELECT COUNT(*) FROM decisions" + where, values).fetchone()[0]
                total_groups = db.execute(
                    f"SELECT COUNT(*) FROM (SELECT 1 FROM decisions{where} GROUP BY {group_cols})",
                    values,
                ).fetchone()[0]
                db_rows = db.execute(
                    f"SELECT project, role, agent, tool, capability, decision, {reason_expr}, "
                    f"COUNT(*) AS count, COUNT(DISTINCT chat) AS chats, MIN(date) AS first_seen, "
                    f"MAX(date) AS last_seen, MAX(target) AS sample_target "
                    f"FROM decisions{where} GROUP BY {group_cols} ORDER BY count DESC, last_seen DESC LIMIT ? OFFSET ?",
                    values + [limit, offset],
                ).fetchall()
                items = []
                for r in db_rows:
                    pid = r["project"] or None
                    proj = projects_by_id.get(pid.lower()) if pid else None
                    entry = {
                        "project_id": pid,
                        "project": proj.get("name") if isinstance(proj, dict) else None,
                        "role": r["role"],
                        "agent": r["agent"],
                        "tool": r["tool"],
                        "capability": r["capability"],
                        "decision": r["decision"],
                        "count": r["count"],
                        "chats": r["chats"],
                        "first_seen": common.local_iso(r["first_seen"]),
                        "last_seen": common.local_iso(r["last_seen"]),
                        "sample_target": common.short(r["sample_target"], 200) if r["sample_target"] is not None else None,
                    }
                    if r["reason"] is not None:
                        entry["reason"] = r["reason"]
                    items.append(entry)
                result = {
                    "status": "ok",
                    "as_of": common.as_of_now(),
                    "mode": "summary",
                    "untrusted_data": True,
                    "total_decisions": total_decisions,
                    "total_groups": total_groups,
                    "groups": items,
                    "next_offset": offset + len(items) if offset + len(items) < total_groups else None,
                }
    except sqlite3.Error as exc:
        ctx.drop_connection(ledger_path)
        raise common.classify_sqlite_error(exc, ledger_path, label="capability-ledger.sqlite") from None

    result = common.sanitize_output(result)
    budget = common.effective_budget(ctx.max_observation_bytes)
    if budget is not None:
        total_for_list = {"events": result.get("total_events", 0), "summary": result.get("total_groups", 0), "daily": result.get("total_rows", 0)}[mode]
        def _on_drop(res, _dropped):
            res["next_offset"] = offset + len(res[list_key]) if offset + len(res[list_key]) < total_for_list else None
        common.shape_utf8_budget(result, budget, list_key=list_key, drop_from="end", on_drop=_on_drop)
    return result
