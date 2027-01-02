"""Read-only history of the Coordinator-Assistant's decisions (`assistant_decision_history`) for Switchboard.

Gated by `--app-state`. Reads `assistant_decisions` of `autonomy-ledger.sqlite` with `PRAGMA query_only=ON`.
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import os
import sqlite3


_COMMON_MODULE = None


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


LEDGER_LABEL = "autonomy-ledger.sqlite"
TEXT_COLUMNS = ("id", "run_id", "episode_key", "project_id", "mode", "action", "title", "rationale", "item_key", "chat_id",
                "user_feedback", "override_reason", "outcome_status", "redo_state", "redo_target_sha")
DATE_COLUMNS = ("feedback_at", "dismissed_at", "created_at", "updated_at")
SUMMARY_SQL = (
    "SELECT COUNT(*) AS total, COUNT(user_feedback) AS evaluated, "
    "COALESCE(SUM(mode = 'shadow'), 0) AS shadow_total, "
    "COALESCE(SUM(mode = 'shadow' AND user_feedback IS NOT NULL), 0) AS shadow_evaluated, "
    "COALESCE(SUM(mode = 'live'), 0) AS live_total, COUNT(redo_state) AS redos FROM assistant_decisions"
)
SUMMARY_KEYS = ("total", "evaluated", "shadow_total", "shadow_evaluated", "live_total", "redos")


def _projects(ctx):
    """The app's projects, or none while it has no state yet."""
    common = _common()
    try:
        projects = ctx.load_app_state().get("projects")
    except common.StoreError as exc:
        if exc.code != "missing":
            raise
        projects = None
    return [p for p in projects if isinstance(p, dict) and p.get("id")] if isinstance(projects, list) else []


def assistant_decision_history(ctx, arguments):
    common = _common()
    allowed_keys = {"project", "mode", "include_dismissed", "limit", "offset"}
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments")
    project = arguments.get("project")
    if project is not None and (not isinstance(project, str) or not project.strip()):
        raise ValueError("project must be a non-empty string")
    mode = arguments.get("mode")
    if mode not in (None, "shadow", "live"):
        raise ValueError("mode must be shadow or live")
    include_dismissed = arguments.get("include_dismissed", False)
    if not isinstance(include_dismissed, bool):
        raise ValueError("include_dismissed must be a boolean")
    limit = arguments.get("limit", 30)
    if type(limit) is not int or not (1 <= limit <= 100):
        raise ValueError("limit must be an integer between 1 and 100")
    offset = arguments.get("offset", 0)
    if type(offset) is not int or offset < 0:
        raise ValueError("offset must be a non-negative integer")

    projects = _projects(ctx)
    names = {str(p["id"]).lower(): p.get("name") for p in projects}
    filters, values = [], []
    if project is not None:
        needle = project.strip()
        target = needle if common.UUID.fullmatch(needle) else str(common.find_project(projects, needle, include_removed=True)["id"])
        filters.append("LOWER(project_id) = ?")
        values.append(target.lower())
    if mode is not None:
        filters.append("mode = ?")
        values.append(mode)
    if not include_dismissed:
        filters.append("dismissed_at IS NULL")
    where = (" WHERE " + " AND ".join(filters)) if filters else ""

    result = {"untrusted_data": True, "summary": dict.fromkeys(SUMMARY_KEYS, 0), "decisions": [], "total": 0, "limit": limit, "offset": offset}
    ledger_path = os.path.join(str(ctx.root), LEDGER_LABEL)
    try:
        db = ctx.connect_ro(ledger_path, label=LEDGER_LABEL)
    except common.StoreError as exc:
        if exc.code == "missing":
            return result
        raise
    try:
        columns = {row[1] for row in db.execute("PRAGMA table_info(assistant_decisions)").fetchall()}
        if not columns:
            return result
        summary = db.execute(SUMMARY_SQL + where, values).fetchone()
        result["summary"] = {key: summary[key] for key in SUMMARY_KEYS}
        result["total"] = summary["total"]
        # Older ledgers have no `redo_target_sha`.
        selected = ", ".join(c if c in columns else f"NULL AS {c}" for c in TEXT_COLUMNS + DATE_COLUMNS)
        rows = db.execute(f"SELECT {selected} FROM assistant_decisions{where} ORDER BY created_at DESC, id LIMIT ? OFFSET ?",
                          values + [limit, offset]).fetchall()
    except sqlite3.Error as exc:
        ctx.drop_connection(ledger_path)
        raise common.classify_sqlite_error(exc, ledger_path, label=LEDGER_LABEL) from None
    for row in rows:
        entry = {column: row[column] for column in TEXT_COLUMNS}
        entry["project_name"] = names.get(str(row["project_id"]).lower())
        entry.update({column: common.local_iso(row[column]) if row[column] is not None else None for column in DATE_COLUMNS})
        result["decisions"].append(entry)

    result = common.sanitize_output(result)
    budget = common.effective_budget(ctx.max_observation_bytes)
    if budget is not None:
        common.shape_utf8_budget(result, budget, list_key="decisions", drop_from="end",
                                 text_fields=("rationale", "user_feedback", "override_reason", "title"))
    return result
