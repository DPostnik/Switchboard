"""Read-only account limits state tool (`get_account_limits`) for Switchboard.

Gated by `--app-state`. Reads only `account-limits.json`, which the app writes without emails, account labels, account IDs
or tokens, and returns only the fields named here. `refresh` asks the running app for new limits; any failure of that
falls back to the stored ones.
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import os
import time
from datetime import datetime

AGENTS = ("claude", "codex", "antigravity")
SNAPSHOT_NAME = "account-limits.json"
REFRESH_FOLDER = "account-limits-refresh"
SNAPSHOT_VERSION = 1
STALE_SECONDS = 1800  # `CoordinatorQuotaFloor.maximumAge`
DEFAULT_FLOOR = 10  # `CoordinatorQuotaFloor.minimumRemainingPercent`
# `AccountLimitsRefreshReply.Status` in the app.
REFRESH_STATUSES = ("refreshed", "throttled", "timeout", "not_updated", "not_connected")


def _sibling(name):
    key = f"_swb_chatdir_{name}"
    existing = sys.modules.get(key)
    if existing is not None:
        return existing
    path = os.path.join(os.path.dirname(os.path.realpath(__file__)), f"{name}.py")
    spec = importlib.util.spec_from_file_location(key, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Runtime module {name}.py is unavailable")
    module = importlib.util.module_from_spec(spec)
    sys.modules[key] = module
    try:
        spec.loader.exec_module(module)
    except Exception as exc:
        sys.modules.pop(key, None)
        raise RuntimeError(f"Failed to load {name}.py: {exc}") from None
    return module


def _refresh(root, agent, timeout, poll_interval):
    folder = os.path.join(root, REFRESH_FOLDER)
    # The app creates the folder; without it nobody would answer.
    if not os.path.isdir(folder):
        return "timeout"
    try:
        answer = _sibling("archive").exchange(folder, {"agent": agent} if agent else {}, timeout, poll_interval)
    except (RuntimeError, OSError, ValueError):
        return "timeout"
    status = answer.get("status") if isinstance(answer, dict) else None
    return status if status in REFRESH_STATUSES else "timeout"


def _dicts(raw):
    return [item for item in raw if isinstance(item, dict)] if isinstance(raw, list) else []


def _number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _timestamp(value):
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except (AttributeError, ValueError):
        return None


def _connection_view(raw, floor, now):
    buckets = [{
        "id": bucket.get("id"),
        "name": bucket.get("name"),
        "windows": [{
            "id": window.get("id"),
            "remaining_percent": _number(window.get("remaining_percent")),
            "duration_minutes": _number(window.get("duration_minutes")),
            "resets_at": window.get("resets_at"),
        } for window in _dicts(bucket.get("windows"))],
    } for bucket in _dicts(raw.get("buckets"))]
    sticky = [{key: window.get(key) for key in ("bucket_id", "bucket_name", "window", "remaining_percent", "resets_at")}
              for window in _dicts(raw.get("sticky_low_windows"))]
    fetched = _timestamp(raw.get("fetched_at"))
    age = None if fetched is None else max(0, int(now - fetched))
    stale = age is None or age > STALE_SECONDS
    allowed = raw.get("ordinary_usage_allowed")
    sticky_low = raw.get("sticky_low") is True

    def active(window):
        resets = _timestamp(window["resets_at"])
        return resets is None or resets > now

    remaining = [window["remaining_percent"] for bucket in buckets for window in bucket["windows"]]
    below = (allowed is False
             or any(value is not None and value < floor for value in remaining)
             or (stale and sticky_low and any(active(window) for window in sticky)))
    return {
        "connection_id": raw.get("connection_id"),
        "provider_kind": raw.get("provider_kind"),
        "connected": raw.get("connected") is True,
        "used_by_autonomy": raw.get("used_by_autonomy") is True,
        "fetched_at": raw.get("fetched_at"),
        "age_seconds": age,
        "stale": stale,
        "below_autonomy_floor": below,
        "ordinary_usage_allowed": allowed if isinstance(allowed, bool) else None,
        "sticky_low": sticky_low,
        "sticky_low_windows": sticky,
        "buckets": buckets,
    }


def get_account_limits(ctx, arguments, timeout=6.0, poll_interval=0.1):
    if arguments.keys() - {"agent", "refresh"}:
        raise ValueError("Unexpected arguments")
    agent = arguments.get("agent")
    if agent is not None and agent not in AGENTS:
        raise ValueError("agent must be one of: " + ", ".join(AGENTS))
    refresh = arguments.get("refresh", False)
    if not isinstance(refresh, bool):
        raise ValueError("refresh must be a boolean")

    common = _sibling("_common")
    status = _refresh(ctx.root, agent, timeout, poll_interval) if refresh else "not_requested"
    try:
        snapshot = common.load_json_file(os.path.join(ctx.root, SNAPSHOT_NAME), label=SNAPSHOT_NAME)
    except common.StoreError as exc:
        if exc.code != "missing":
            raise
        snapshot, status = None, "unavailable"
    if snapshot is not None and snapshot.get("version") != SNAPSHOT_VERSION:
        raise common.StoreError("corrupt", f"Unsupported version of {SNAPSHOT_NAME}")

    data = snapshot or {}
    floor = _number(data.get("autonomy_quota_floor_percent"))
    floor = DEFAULT_FLOOR if floor is None else floor
    now = time.time()
    result = common.sanitize_output({
        "status": "missing" if snapshot is None else "ok",
        "as_of": common.as_of_now(),
        "generated_at": data.get("generated_at"),
        "refresh_status": status,
        "autonomy_quota_floor_percent": floor,
        "untrusted_data": True,
        "connections": [_connection_view(entry, floor, now) for entry in _dicts(data.get("connections"))
                        if agent is None or entry.get("provider_kind") == agent],
    })
    return common.shape_utf8_budget(result, common.effective_budget(ctx.max_observation_bytes), list_key="connections",
                                    hint="Pass `agent` to read one provider.")
