"""Read-only project settings state tool (`get_project_settings`) for Switchboard.

Gated by `--app-state`. Uses a strict allowlist over `SavedState` (`metadata.sqlite`).
Never reads or returns `mailAccount`, Keychain secrets, or unknown fields on `Project`.
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import os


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


def _project_view(entry, catalog, include_origins=False):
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
        "keychain_items": _keychain_items_view(entry.get("keychainItems")),
        "proxy_credentials": _proxy_credentials_view(entry.get("proxyCredentials")),
    }
    if include_origins:
        out["grant_origins"] = _grant_origins_view(entry.get("grantOrigins"))
    return out


def get_project_settings(ctx, arguments):
    common = _common()
    allowed_keys = {"project", "include_hidden", "include_origins", "limit", "offset"}
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")

    project_query = arguments.get("project")
    if project_query is not None and (not isinstance(project_query, str) or not project_query.strip()):
        raise ValueError("project must be a non-empty string / project должен быть непустой строкой")
    include_hidden = arguments.get("include_hidden", True)
    if not isinstance(include_hidden, bool):
        raise ValueError("include_hidden must be a boolean / include_hidden должен быть boolean")
    include_origins = arguments.get("include_origins", False)
    if not isinstance(include_origins, bool):
        raise ValueError("include_origins must be a boolean / include_origins должен быть boolean")
    limit = arguments.get("limit", 20)
    if type(limit) is not int or not (1 <= limit <= 50):
        raise ValueError("limit must be an integer between 1 and 50 / limit должен быть целым от 1 до 50")
    offset = arguments.get("offset", 0)
    if type(offset) is not int or offset < 0:
        raise ValueError("offset must be a non-negative integer / offset должен быть неотрицательным целым числом")

    try:
        app = ctx.load_app_state()
    except common.StoreError as exc:
        if exc.code == "missing":
            return {
                "status": "missing",
                "as_of": common.as_of_now(),
                "shared_roots": [],
                "total_projects": 0,
                "projects": [],
                "next_offset": None,
            }
        raise

    raw_projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    catalog = common.build_role_catalog(app)
    shared_roots = _roots_view(app.get("sharedRoots"))

    if project_query is not None:
        matched = common.find_project(raw_projects, project_query, include_removed=False)
        selected = [matched]
    else:
        selected = [
            p for p in raw_projects
            if isinstance(p, dict) and not p.get("removed") and p.get("id") and p.get("name")
            and (include_hidden or not p.get("hidden"))
        ]

    total_projects = len(selected)
    page = selected[offset:offset + limit]
    items = [_project_view(entry, catalog, include_origins=include_origins) for entry in page]

    result = {
        "status": "ok",
        "as_of": common.as_of_now(),
        "shared_roots": shared_roots,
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
