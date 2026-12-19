"""Read-only scheduled jobs state tools (`list_scheduled_jobs`, `get_scheduled_job`) for Switchboard.

Gated by `--app-state`. Reads `scheduled-jobs.json` and `metadata.sqlite` (`state['app']`).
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


ENGINE_ALIASES = {
    "codex": "codex",
    "openai": "codex",
    "claude": "claude",
    "claude-code": "claude",
    "claude code": "claude",
    "antigravity": "antigravity",
    "agy": "antigravity",
    "gemini": "gemini",
    "gemini-cli": "gemini",
    "gemini cli": "gemini",
}


def _load_job_ledger(root):
    common = _common()
    path = os.path.join(str(root), "scheduled-jobs.json")
    data = common.load_json_file(path, label="scheduled-jobs.json")
    version = data.get("version")
    if version != 1:
        raise common.StoreError(
            "unsupported_version",
            f"Unsupported scheduled-jobs.json version: {version} (expected 1) / Неподдерживаемая версия scheduled-jobs.json: {version}",
        )
    jobs = data.get("jobs")
    runs = data.get("runs")
    if not isinstance(jobs, list) or not isinstance(runs, list):
        raise common.StoreError("corrupt", "Invalid jobs/runs lists in scheduled-jobs.json / Некорректная структура scheduled-jobs.json")
    return jobs, runs


def _load_app_optional(ctx):
    common = _common()
    try:
        return ctx.load_app_state()
    except common.StoreError as exc:
        if exc.code == "missing":
            return {}
        raise


def _browser_import_view(raw):
    if not isinstance(raw, dict):
        return None
    profile = raw.get("profile")
    site = raw.get("site")
    if profile is None and site is None:
        return None
    return {"profile": profile, "site": site}


def _schedule_view(raw):
    common = _common()
    if not isinstance(raw, dict):
        return None
    out = {
        "rule": raw.get("rule"),
        "time_zone": raw.get("timeZone"),
    }
    if raw.get("once") is not None:
        out["once"] = common.local_iso(raw.get("once"), reference=True)
    return out


def _quota_wait_summary(raw):
    common = _common()
    if not isinstance(raw, dict):
        return None
    out = {}
    if raw.get("resetAt") is not None:
        out["reset_at"] = common.local_iso(raw.get("resetAt"), reference=True)
    if raw.get("nextCheckAt") is not None:
        out["next_check_at"] = common.local_iso(raw.get("nextCheckAt"), reference=True)
    if raw.get("checkCount") is not None:
        out["check_count"] = raw.get("checkCount")
    if raw.get("coalescedOccurrences") is not None:
        out["coalesced_occurrences"] = raw.get("coalescedOccurrences")
    if raw.get("model"):
        out["model"] = raw.get("model")
    return out or None


def _run_view(run, output_limit=300, include_quota_detail=False):
    common = _common()
    thread_id = run.get("threadID")
    raw_output = str(run.get("output") or "")
    out = {
        "run_id": str(run.get("id") or ""),
        "status": run.get("status"),
        "engine": run.get("engine"),
        "started": common.local_iso(run.get("started"), reference=True),
        "finished": common.local_iso(run.get("finished"), reference=True) if run.get("finished") is not None else None,
        "execution_started_at": common.local_iso(run.get("executionStartedAt"), reference=True) if run.get("executionStartedAt") is not None else None,
        "execution_model": run.get("executionModel"),
        "chat_id": str(thread_id) if thread_id else None,
        "link": ("switchboard-chat:" + str(thread_id)) if thread_id else None,
        "turn": str(run.get("turnID")) if run.get("turnID") else None,
    }
    qw = run.get("quotaWait")
    if include_quota_detail:
        out["quota_wait"] = _quota_wait_summary(qw)
        if raw_output:
            if len(raw_output) > output_limit:
                out["output"] = raw_output[:output_limit] + "…"
                out["output_truncated"] = True
                out["output_total_chars"] = len(raw_output)
            else:
                out["output"] = raw_output
        else:
            out["output"] = ""
        out["untrusted_data"] = True
    else:
        out["has_quota_wait"] = isinstance(qw, dict)
        if isinstance(qw, dict) and qw.get("resetAt") is not None:
            out["quota_reset_at"] = common.local_iso(qw.get("resetAt"), reference=True)
        if raw_output:
            out["output_excerpt"] = common.short(raw_output, output_limit)
    return out


def _runs_by_job(runs):
    grouped = {}
    for r in runs:
        if not isinstance(r, dict) or not r.get("jobID"):
            continue
        grouped.setdefault(str(r["jobID"]).lower(), []).append(r)
    for job_runs in grouped.values():
        job_runs.sort(key=lambda r: (r.get("started") if isinstance(r.get("started"), (int, float)) else 0), reverse=True)
    return grouped


def _job_summary(job, projects_by_id, catalog, runs_for_job, include_recent_runs):
    common = _common()
    pid = str(job.get("projectID") or "")
    project = projects_by_id.get(pid.lower())
    effective_role, clamped = common.job_resolved_role(job, project, catalog)
    precond = job.get("precondition")
    routine = job.get("routine")
    routine_def = routine.get("definition") if isinstance(routine, dict) else None
    item = {
        "job_id": str(job.get("id") or ""),
        "name": job.get("name") or "",
        "enabled": bool(job.get("enabled")),
        "engine": job.get("engine"),
        "project_id": pid or None,
        "project_name": project.get("name") if isinstance(project, dict) else None,
        "model": job.get("model") or None,
        "effort": job.get("effort") or None,
        "route": job.get("route"),
        "role_id": effective_role["id"],
        "configured_role_id": job.get("roleID"),
        "role_clamped": clamped,
        "schedule": _schedule_view(job.get("schedule")),
        "next_run": common.local_iso(job.get("nextRun"), reference=True) if job.get("nextRun") is not None else None,
        "browser_session_import": _browser_import_view(job.get("browserSessionImport")),
        "has_precondition": isinstance(precond, dict) and bool(str(precond.get("command") or "").strip()),
        "has_routine": isinstance(routine, dict),
        "routine_name": routine_def.get("name") if isinstance(routine_def, dict) else None,
        "keep_chats_active": bool(job.get("keepChatsActive")),
        "source": job.get("source"),
        "source_disabled": bool(job.get("sourceDisabled")),
        "total_runs": len(runs_for_job),
    }
    if include_recent_runs > 0:
        item["recent_runs"] = [_run_view(r, output_limit=240, include_quota_detail=False) for r in runs_for_job[:include_recent_runs]]
    return item


def _check_int_arg(arguments, key, default, low, high):
    val = arguments.get(key, default)
    if type(val) is not int or not (low <= val <= high):
        raise ValueError(f"{key} must be an integer between {low} and {high} / {key} должен быть целым от {low} до {high}")
    return val


def list_scheduled_jobs(ctx, arguments):
    common = _common()
    allowed_keys = {"project", "enabled", "engine", "include_recent_runs", "limit", "offset"}
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    include_recent_runs = _check_int_arg(arguments, "include_recent_runs", 1, 0, 5)
    limit = _check_int_arg(arguments, "limit", 20, 1, 50)
    offset = _check_int_arg(arguments, "offset", 0, 0, 100000)

    enabled_filter = arguments.get("enabled")
    if enabled_filter is not None and not isinstance(enabled_filter, bool):
        raise ValueError("enabled must be a boolean / enabled должен быть boolean")
    engine_raw = arguments.get("engine")
    engine_filter = None
    if engine_raw is not None:
        if not isinstance(engine_raw, str) or not engine_raw.strip():
            raise ValueError("engine must be a non-empty string / engine должен быть непустой строкой")
        engine_filter = ENGINE_ALIASES.get(engine_raw.strip().lower(), engine_raw.strip().lower())
    project_filter = arguments.get("project")
    if project_filter is not None and (not isinstance(project_filter, str) or not project_filter.strip()):
        raise ValueError("project must be a non-empty string / project должен быть непустой строкой")

    try:
        jobs, runs = _load_job_ledger(ctx.root)
    except common.StoreError as exc:
        if exc.code == "missing":
            return {
                "status": "missing",
                "as_of": common.as_of_now(),
                "total_jobs": 0,
                "jobs": [],
                "next_offset": None,
            }
        raise

    app = _load_app_optional(ctx)
    projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    projects_by_id = {str(p["id"]).lower(): p for p in projects if isinstance(p, dict) and p.get("id")}
    catalog = common.build_role_catalog(app)

    target_project_id = None
    if project_filter is not None:
        matched_proj = common.find_project(projects, project_filter, include_removed=True)
        target_project_id = str(matched_proj["id"]).lower()

    runs_map = _runs_by_job(runs)
    filtered = []
    for job in jobs:
        if not isinstance(job, dict) or not job.get("id"):
            continue
        if enabled_filter is not None and bool(job.get("enabled")) != enabled_filter:
            continue
        if engine_filter is not None and str(job.get("engine") or "").lower() != engine_filter:
            continue
        if target_project_id is not None and str(job.get("projectID") or "").lower() != target_project_id:
            continue
        filtered.append(job)

    filtered.sort(key=lambda j: (not bool(j.get("enabled")), str(j.get("name") or "").lower(), str(j.get("id") or "")))
    total_jobs = len(filtered)
    page = filtered[offset:offset + limit]
    items = [
        _job_summary(job, projects_by_id, catalog, runs_map.get(str(job["id"]).lower(), []), include_recent_runs)
        for job in page
    ]
    result = {
        "status": "ok",
        "as_of": common.as_of_now(),
        "untrusted_data": True,
        "total_jobs": total_jobs,
        "jobs": items,
        "next_offset": offset + len(items) if offset + len(items) < total_jobs else None,
    }
    result = common.sanitize_output(result)
    budget = common.effective_budget(ctx.max_observation_bytes)
    if budget is not None:
        def _on_drop(res, _dropped):
            res["next_offset"] = offset + len(res["jobs"]) if offset + len(res["jobs"]) < total_jobs else None
        common.shape_utf8_budget(result, budget, list_key="jobs", drop_from="end", on_drop=_on_drop)
    return result


def get_scheduled_job(ctx, arguments):
    common = _common()
    allowed_keys = {"id", "runs_limit", "include_prompt", "prompt_max_chars"}
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    query = arguments.get("id")
    if not isinstance(query, str) or not query.strip():
        raise ValueError("id is required / Параметр id обязателен")
    runs_limit = _check_int_arg(arguments, "runs_limit", 5, 0, 20)
    include_prompt = arguments.get("include_prompt", True)
    if not isinstance(include_prompt, bool):
        raise ValueError("include_prompt must be a boolean / include_prompt должен быть boolean")
    explicit_prompt_chars = arguments.get("prompt_max_chars") is not None
    prompt_max_chars = _check_int_arg(arguments, "prompt_max_chars", 4000, 100, 20000)

    try:
        jobs, runs = _load_job_ledger(ctx.root)
    except common.StoreError as exc:
        if exc.code == "missing":
            return {
                "status": "missing",
                "as_of": common.as_of_now(),
                "job": None,
            }
        raise

    job = common.find_job(jobs, query)
    app = _load_app_optional(ctx)
    projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    projects_by_id = {str(p["id"]).lower(): p for p in projects if isinstance(p, dict) and p.get("id")}
    catalog = common.build_role_catalog(app)
    runs_map = _runs_by_job(runs)
    job_runs = runs_map.get(str(job["id"]).lower(), [])

    detail = _job_summary(job, projects_by_id, catalog, job_runs, include_recent_runs=0)
    detail["accepts_external_policy"] = job.get("acceptsExternalPolicy")
    precond = job.get("precondition")
    if isinstance(precond, dict) and str(precond.get("command") or "").strip():
        detail["precondition"] = {
            "command": str(precond.get("command") or "")[:1000],
            "timeout": precond.get("timeout"),
        }
    else:
        detail["precondition"] = None
    routine = job.get("routine")
    if isinstance(routine, dict):
        rdef = routine.get("definition") if isinstance(routine.get("definition"), dict) else {}
        detail["routine"] = {
            "id": rdef.get("id"),
            "name": rdef.get("name"),
            "language": routine.get("language"),
        }
    else:
        detail["routine"] = None

    if include_prompt:
        raw_prompt = str(job.get("prompt") or "")
        if len(raw_prompt) > prompt_max_chars:
            detail["prompt"] = raw_prompt[:prompt_max_chars] + "…"
            detail["prompt_truncated"] = True
            detail["prompt_total_chars"] = len(raw_prompt)
        else:
            detail["prompt"] = raw_prompt
            detail["prompt_truncated"] = False
            detail["prompt_total_chars"] = len(raw_prompt)

    runs_list = [_run_view(r, output_limit=1000, include_quota_detail=True) for r in job_runs[:runs_limit]]
    result = {
        "status": "ok",
        "as_of": common.as_of_now(),
        "untrusted_data": True,
        "job": detail,
        "runs": runs_list,
    }
    result = common.sanitize_output(result)
    budget = common.effective_budget(
        ctx.max_observation_bytes,
        requested_chars=prompt_max_chars if explicit_prompt_chars else None,
    )
    if budget is not None:
        common.shape_utf8_budget(
            result,
            budget,
            list_key="runs",
            drop_from="end",
            text_fields=("prompt", "output", "command", "text"),
        )
    return result

