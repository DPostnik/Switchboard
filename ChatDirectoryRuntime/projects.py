"""Read-only project settings state tool (`get_project_settings`) for Switchboard.

Gated by `--app-state`. Uses a strict allowlist over `SavedState` (`metadata.sqlite`).
Never reads or returns `mailAccount`, Keychain secrets, or unknown fields on `Project`.
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import json
import os
import re
import stat


_COMMON_MODULE = None
# The same defaults and limits as `CodingWorkerSettings` in the app; both sides read `coding-worker-settings-parity.json`.
CODING_WORKER_DEFAULTS = {"enabled": True, "model": "claude-opus-5-6", "effort": "medium", "max_turns": 45, "timeout_seconds": 1200}
CODING_WORKER_TURN_LIMITS = (5, 60)
CODING_WORKER_TIMEOUT_LIMITS = (60, 1800)
AUTONOMY_MODES = ("off", "groomingOnly", "branchOnly", "fullCycle")
SELF_HEALING_MODES = ("off", "shadow", "live")
ASSISTANT_MODES = ("off", "shadow", "live")
DELIVERY_BOUNDARIES = ("own", "client")
# `AutoArchiveTimeout` in the app: minutes, and the whole hours of older builds.
AUTO_ARCHIVE_MINUTES = (20, 60, 240, 1440, 4320)
AUTO_ARCHIVE_LEGACY_HOURS = (1, 4, 24, 72)
# `ProjectMCPServers` in the app: the same file, size limit and names.
MCP_FILE = ".mcp.json"
MCP_FILE_LIMIT = 64 * 1024
MCP_NAME = re.compile(r"[A-Za-z0-9_-]{1,64}")
MCP_RESERVED_NAMES = {"switchboard_user_chrome", "switchboard_browser", "switchboard_chats", "switchboard_mail", "switchboard_memory"}
MCP_RESERVED_PREFIX = "claude_ai"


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


def _roots_view(raw):
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw:
        if isinstance(item, dict) and isinstance(item.get("path"), str) and item["path"]:
            out.append({"path": item["path"], "writable": bool(item.get("writable"))})
    return out


def _string_list(raw):
    if not isinstance(raw, list):
        return []
    return [str(x) for x in raw if isinstance(x, str)]


def _chat_models_view(raw):
    if not isinstance(raw, dict):
        return {}
    out = {}
    for agent_key, choice in sorted(raw.items()):
        if not isinstance(agent_key, str) or not isinstance(choice, dict):
            continue
        entry = {}
        if isinstance(choice.get("model"), str) and choice["model"]:
            entry["model"] = choice["model"]
        if isinstance(choice.get("effort"), str) and choice["effort"]:
            entry["effort"] = choice["effort"]
        if entry:
            out[agent_key] = entry
    return out


def _keychain_items_view(raw):
    # Decision 3c.1: non-secret item names only (`service`, optional `account`); never reads Keychain values.
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        service = item.get("service")
        if not isinstance(service, str) or not service:
            continue
        entry = {"service": service}
        account = item.get("account")
        if isinstance(account, str) and account:
            entry["account"] = account
        out.append(entry)
    return out


def _proxy_credentials_view(raw):
    # Decision 3c.1: non-secret metadata only (`name`, `upstream` without userinfo, `env_var`); no secrets.
    common = _common()
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        name = item.get("name")
        if not isinstance(name, str) or not name:
            continue
        out.append({
            "name": name,
            "upstream": common.strip_url_userinfo(item.get("upstream")),
            "env_var": item.get("envVar") if isinstance(item.get("envVar"), str) else None,
        })
    return out


def _ssh_targets_view(raw):
    # Non-secret metadata only (`user`, `host`, optional `port`); never expose `keyName`.
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        host = item.get("host")
        user = item.get("user")
        if not isinstance(host, str) or not host or not isinstance(user, str) or not user:
            continue
        entry = {"user": user, "host": host}
        port = item.get("port")
        if type(port) is int and 1 <= port <= 65535 and port != 22:
            entry["port"] = port
        out.append(entry)
    return out


def _grant_origins_view(raw):
    common = _common()
    if not isinstance(raw, dict):
        return {}
    out = {}
    for key, origin in sorted(raw.items()):
        if not isinstance(key, str) or not isinstance(origin, dict):
            continue
        entry = {
            "added_at": common.local_iso(origin.get("addedAt"), reference=True),
            "source": origin.get("source"),
        }
        if isinstance(origin.get("chatID"), str) and origin["chatID"]:
            entry["chat_id"] = origin["chatID"]
        if isinstance(origin.get("reason"), str) and origin["reason"]:
            entry["reason"] = origin["reason"]
        out[key] = entry
    return out


def _coding_worker_field(raw, key, kind, fallback):
    """`raw[key]` of exactly the type `kind`, stripped when it is text; a missing, mistyped or blank value gives `fallback`."""
    value = raw.get(key) if isinstance(raw, dict) else None
    if type(value) is not kind:
        return fallback
    return (value.strip() or fallback) if kind is str else value


def _coding_worker_settings(raw):
    """`SavedState.resolvedCodingWorker`: the app-wide settings."""
    defaults = CODING_WORKER_DEFAULTS
    turns = _coding_worker_field(raw, "maxTurns", int, defaults["max_turns"])
    timeout = _coding_worker_field(raw, "timeoutSeconds", int, defaults["timeout_seconds"])
    return {
        "enabled": _coding_worker_field(raw, "enabled", bool, defaults["enabled"]),
        "model": _coding_worker_field(raw, "model", str, defaults["model"]),
        "effort": _coding_worker_field(raw, "effort", str, defaults["effort"]),
        "max_turns": min(max(turns, CODING_WORKER_TURN_LIMITS[0]), CODING_WORKER_TURN_LIMITS[1]),
        "timeout_seconds": min(max(timeout, CODING_WORKER_TIMEOUT_LIMITS[0]), CODING_WORKER_TIMEOUT_LIMITS[1]),
    }


def _project_coding_worker(raw, app_settings):
    """`CodingWorkerOverride.resolved(against:)`: a project overrides only these three fields."""
    return {
        **app_settings,
        "enabled": _coding_worker_field(raw, "enabled", bool, app_settings["enabled"]),
        "model": _coding_worker_field(raw, "model", str, app_settings["model"]),
        "effort": _coding_worker_field(raw, "effort", str, app_settings["effort"]),
    }


def _text(raw):
    return raw if isinstance(raw, str) and raw else None


def _choice(raw, allowed):
    """A stored enum value; an unknown one counts as the first, as in the app."""
    return raw if isinstance(raw, str) and raw in allowed else allowed[0]


def _memory_scope(raw):
    if isinstance(raw, dict):
        raw = f"shared:{raw.get('slug')}" if raw.get("kind") == "shared" else raw.get("kind")
    if raw in ("personal", "off"):
        return raw
    return raw if isinstance(raw, str) and re.fullmatch(r"shared:(?!project-|shared-|(?:isolated|personal|off)$)[a-z0-9][a-z0-9_-]{0,47}", raw) else "isolated"


def _available_mcp_servers(project_path):
    """Names of the usable servers in the project's `.mcp.json`; never a command, URL or environment value."""
    if not _text(project_path) or not os.path.isabs(project_path):
        return []
    try:
        # O_NONBLOCK: a FIFO in place of the file must not hang the server.
        descriptor = os.open(os.path.join(project_path, MCP_FILE), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                return []
            data = stream.read(MCP_FILE_LIMIT + 1)
        servers = json.loads(data).get("mcpServers") if len(data) <= MCP_FILE_LIMIT else None
    except (OSError, ValueError, AttributeError, RecursionError):
        return []
    return sorted(
        name for name, definition in (servers.items() if isinstance(servers, dict) else ())
        if MCP_NAME.fullmatch(name) and name not in MCP_RESERVED_NAMES and not name.startswith(MCP_RESERVED_PREFIX)
        and isinstance(definition, dict) and (_text(definition.get("command")) or _text(definition.get("url")))
    )


def _auto_archive_view(app):
    """`SavedState.resolvedAutoArchiveTimeout`."""
    minutes, hours = app.get("autoArchiveTimeoutMinutes"), app.get("autoArchiveTimeoutHours")
    if type(minutes) is not int or minutes not in AUTO_ARCHIVE_MINUTES:
        minutes = hours * 60 if type(hours) is int and hours in AUTO_ARCHIVE_LEGACY_HOURS else AUTO_ARCHIVE_MINUTES[0]
    return {"enabled": app.get("autoArchiveInactiveChats") is not False, "timeout_minutes": minutes}


def _delivery_boundary(raw):
    """`Project.resolvedDeliveryBoundary`: absent defaults to `own`; any unknown value fails closed to `client`."""
    if raw is None:
        return "own"
    return raw if isinstance(raw, str) and raw in DELIVERY_BOUNDARIES else "client"


def _app_view(app, coding_worker, shared_roots):
    """App-wide settings, field by field: a new field of `SavedState` is never returned by itself."""
    routing, hub, auto_summary = app.get("visualTaskRouting"), app.get("backlogHub"), app.get("turnProgressAutoSummary")
    return {
        "coding_worker": coding_worker,
        "visual_task_routing": {
            "enabled": _coding_worker_field(routing, "enabled", bool, True),
            "model": _coding_worker_field(routing, "model", str, CODING_WORKER_DEFAULTS["model"]),
        },
        # The app keeps this switch in its preferences, so it is normally unknown here.
        "turn_progress_auto_summary": auto_summary if isinstance(auto_summary, bool) else None,
        "semantic_memory": app.get("semanticMemoryEnabled") is True,
        "autonomy": {
            "enabled": app.get("coordinatorAutonomyEnabled") is True,
            "self_healing": _choice(app.get("autonomySelfHealingMode"), SELF_HEALING_MODES),
            "assistant_mode": _choice(app.get("assistantMode"), ASSISTANT_MODES),
        },
        "shared_roots": shared_roots,
        "backlog_hub": {
            "hub_path": hub["hubPath"],
            "backlog_file": _text(hub.get("backlogFile")),
            "inbox_folder": _text(hub.get("inboxFolder")),
        } if isinstance(hub, dict) and _text(hub.get("hubPath")) else None,
        "auto_archive": _auto_archive_view(app),
    }


def _project_view(entry, catalog, coding_worker, assistant_enabled_ids=(), include_origins=False):
    common = _common()
    add_ons_raw = entry.get("chatRoleAddOns")
    add_ons = (
        [item for item in common.VALID_ADD_ONS if item in set(add_ons_raw)]
        if isinstance(add_ons_raw, list) else []
    )
    mcp_raw = entry.get("mcpServers")
    approved_mcp = sorted(str(k) for k in mcp_raw.keys() if isinstance(k, str)) if isinstance(mcp_raw, dict) else []
    out = {
        "project_id": str(entry.get("id") or ""),
        "name": str(entry.get("name") or ""),
        "path": entry.get("path"),
        "hidden": bool(entry.get("hidden")),
        "chat_role": common.project_chat_role(entry, catalog)["id"],
        "job_role": common.project_job_role(entry, catalog)["id"],
        "chat_role_add_ons": add_ons,
        "extra_roots": _roots_view(entry.get("extraRoots")),
        "access_presets": _string_list(entry.get("accessPresets")),
        "command_sandbox": entry.get("commandSandbox") is not False,
        "sandbox_commands": _string_list(entry.get("sandboxCommands")),
        "development_env_files": entry.get("developmentEnvFiles") is not False,
        "allowed_domains": _string_list(entry.get("allowedDomains")),
        "cookie_sites": _string_list(entry.get("cookieSites")),
        "approved_mcp_servers": approved_mcp,
        "chat_models": _chat_models_view(entry.get("chatModels")),
        "coding_worker": _project_coding_worker(entry.get("codingWorker"), coding_worker),
        "keychain_items": _keychain_items_view(entry.get("keychainItems")),
        "proxy_credentials": _proxy_credentials_view(entry.get("proxyCredentials")),
        "memory_scope": _memory_scope(entry.get("memoryScope")),
        "ssh_targets": _ssh_targets_view(entry.get("sshTargets")),
        "autonomy_mode": _choice(entry.get("autonomyMode"), AUTONOMY_MODES),
        "delivery_boundary": _delivery_boundary(entry.get("deliveryBoundary")),
        "assistant_enabled": str(entry.get("id") or "").lower() in assistant_enabled_ids,
        "allow_offline_backlog_worker": entry.get("allowOfflineBacklogWorker") is True,
        "autonomy_verify_command": _text(entry.get("autonomyVerifyCommand")),
        "autonomy_prepare_command": _text(entry.get("autonomyVerifyPrepareCommand")),
        "autonomy_hotspots": _string_list(entry.get("autonomyHotspots")),
        "autonomy_protected_paths": _string_list(entry.get("autonomyProtectedPaths")),
        "mcp_servers": {"approved": approved_mcp, "available": _available_mcp_servers(entry.get("path"))},
    }
    if include_origins:
        out["grant_origins"] = _grant_origins_view(entry.get("grantOrigins"))
    return out


def get_project_settings(ctx, arguments):
    common = _common()
    allowed_keys = {"project", "include_hidden", "include_origins", "include_app", "limit", "offset"}
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments")

    project_query = arguments.get("project")
    if project_query is not None and (not isinstance(project_query, str) or not project_query.strip()):
        raise ValueError("project must be a non-empty string")
    include_hidden = arguments.get("include_hidden", True)
    if not isinstance(include_hidden, bool):
        raise ValueError("include_hidden must be a boolean")
    include_origins = arguments.get("include_origins", False)
    if not isinstance(include_origins, bool):
        raise ValueError("include_origins must be a boolean")
    include_app = arguments.get("include_app", True)
    if not isinstance(include_app, bool):
        raise ValueError("include_app must be a boolean")
    limit = arguments.get("limit", 20)
    if type(limit) is not int or not (1 <= limit <= 50):
        raise ValueError("limit must be an integer between 1 and 50")
    offset = arguments.get("offset", 0)
    if type(offset) is not int or offset < 0:
        raise ValueError("offset must be a non-negative integer")

    try:
        app = ctx.load_app_state()
    except common.StoreError as exc:
        if exc.code == "missing":
            return {
                "status": "missing",
                "as_of": common.as_of_now(),
                **({"app": None} if include_app else {}),
                "shared_roots": [],
                "coding_worker": None,
                "total_projects": 0,
                "projects": [],
                "next_offset": None,
            }
        raise

    raw_projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    catalog = common.build_role_catalog(app)
    shared_roots = _roots_view(app.get("sharedRoots"))
    coding_worker = _coding_worker_settings(app.get("codingWorker"))

    if project_query is not None:
        matched = common.find_project(raw_projects, project_query, include_removed=False)
        selected = [matched]
    else:
        selected = [
            p for p in raw_projects
            if isinstance(p, dict) and not p.get("removed") and p.get("id") and p.get("name")
            and (include_hidden or not p.get("hidden"))
        ]

    raw_enabled = app.get("assistantEnabledProjects")
    assistant_enabled_ids = {item.lower() for item in raw_enabled if isinstance(item, str)} if isinstance(raw_enabled, list) else set()
    total_projects = len(selected)
    page = selected[offset:offset + limit]
    items = [_project_view(entry, catalog, coding_worker, assistant_enabled_ids=assistant_enabled_ids, include_origins=include_origins) for entry in page]

    result = {
        "status": "ok",
        "as_of": common.as_of_now(),
        **({"app": _app_view(app, coding_worker, shared_roots)} if include_app else {}),
        "shared_roots": shared_roots,
        "coding_worker": coding_worker,
        "total_projects": total_projects,
        "projects": items,
        "next_offset": offset + len(items) if offset + len(items) < total_projects else None,
    }
    result = common.sanitize_output(result)
    budget = common.effective_budget(ctx.max_observation_bytes)
    if budget is not None:
        def _on_drop(res, _dropped):
            res["next_offset"] = offset + len(res["projects"]) if offset + len(res["projects"]) < total_projects else None
        common.shape_utf8_budget(result, budget, list_key="projects", drop_from="end", on_drop=_on_drop)
    return result
