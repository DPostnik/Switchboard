"""Read-only scheduled jobs state tools (`list_scheduled_jobs`, `get_scheduled_job`) for Switchboard.

Gated by `--app-state`. Reads `scheduled-jobs.json` and `metadata.sqlite` (`state['app']`).
"""
import sys

sys.dont_write_bytecode = True

import importlib.util
import json
import os
from pathlib import Path
import time
import uuid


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


FOUNDATION_EPOCH = 978307200
KNOWN_ENGINES = ("codex", "claude", "antigravity")
KNOWN_EFFORTS = ("none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra")
MAX_CONTROL_PAYLOAD_BYTES = 2_000_000


def _validate_browser_session_import(raw):
    if not isinstance(raw, dict) or set(raw.keys()) != {"profile", "site"}:
        raise ValueError("browser_session_import must be an object with profile and site / browser_session_import должен содержать profile и site")
    profile = raw.get("profile")
    site = raw.get("site")
    if not isinstance(profile, str) or not profile.strip() or any(ord(c) < 32 for c in profile):
        raise ValueError("browser_session_import.profile must be a non-empty string / profile должен быть непустой строкой")
    if not isinstance(site, str) or not site.strip() or any(ord(c) < 32 for c in site):
        raise ValueError("browser_session_import.site must be a non-empty string / site должен быть непустой строкой")
    return {"profile": profile.strip(), "site": site.strip()}


def _send_schedule_control(control_dir, payload, timeout=40.0, poll_interval=0.1):
    root = Path(control_dir)
    if root.is_symlink():
        raise RuntimeError("Invalid schedule-control directory (symlink) / Некорректная папка schedule-control")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    request_id = str(uuid.uuid4()).upper()
    envelope = dict(payload)
    envelope.update(version=1, id=request_id, expires=time.time() - FOUNDATION_EPOCH + 60)
    encoded = json.dumps(envelope, ensure_ascii=False).encode("utf-8")
    if len(encoded) > MAX_CONTROL_PAYLOAD_BYTES:
        raise ValueError("Schedule control request is too large / Запрос управления расписанием слишком большой")
    temp_path = root / (request_id + ".tmp")
    pending_path = root / (request_id + ".request.json")
    response_path = root / (request_id + ".response.json")
    fd = os.open(temp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(encoded)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp_path, pending_path)
    except Exception:
        try:
            os.unlink(temp_path)
        except OSError:
            pass
        raise
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if response_path.exists():
            data = json.loads(response_path.read_text(encoding="utf-8"))
            if data.get("id") != request_id or data.get("version") != 1:
                raise RuntimeError(
                    f"Invalid schedule-control reply (request {request_id}); do not retry / "
                    f"Некорректный ответ schedule-control (запрос {request_id}); не повторяй"
                )
            status = data.get("status")
            if status != "completed":
                detail = data.get("message") or status
                if status == "uncertain":
                    raise RuntimeError(
                        f"Uncertain persistence (request {request_id}): {detail}. Check job state; do not retry automatically. / "
                        f"Неподтверждённое сохранение (запрос {request_id}): {detail}. Проверь состояние и не повторяй автоматически."
                    )
                raise RuntimeError(f"Schedule control rejected (request {request_id}): {detail}")
            return request_id, data
        time.sleep(poll_interval)
    raise RuntimeError(
        f"Timed out waiting for Switchboard scheduler reply (request {request_id}). "
        f"Do not repeat the mutation automatically; inspect the job list first. / "
        f"Нет ответа от планировщика Switchboard (запрос {request_id}). Не повторяй изменение автоматически."
    )


def _resolve_catalog_project_id(ctx, catalog_projects, query):
    needle = query.strip()
    if not needle:
        raise ValueError("project is required / Параметр project обязателен")
    needle_lower = needle.lower()
    by_id = {}
    for item in catalog_projects:
        if isinstance(item, dict) and item.get("id"):
            by_id[str(item["id"]).lower()] = item
    if needle_lower in by_id:
        return str(by_id[needle_lower]["id"]).upper()
    app = _load_app_optional(ctx)
    app_projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    name_by_id = {
        str(p["id"]).lower(): str(p.get("name") or "").strip()
        for p in app_projects
        if isinstance(p, dict) and p.get("id")
    }
    matches = []
    for pid_lower, item in by_id.items():
        path = str(item.get("path") or "")
        basename = os.path.basename(path.rstrip("/")) if path else ""
        app_name = name_by_id.get(pid_lower, "")
        if needle_lower in (app_name.lower(), basename.lower(), path.lower()):
            matches.append(str(item["id"]).upper())
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise ValueError(
            f"Ambiguous project '{needle}' (matches: {', '.join(matches)}); pass project UUID / "
            f"Неоднозначное имя проекта '{needle}'; передай UUID проекта"
        )
    raise ValueError(f"Registered project not found: {needle} / Зарегистрированный проект не найден: {needle}")


def _mutation_job_view(ctx, job):
    common = _common()
    app = _load_app_optional(ctx)
    projects = app.get("projects") if isinstance(app.get("projects"), list) else []
    projects_by_id = {str(p["id"]).lower(): p for p in projects if isinstance(p, dict) and p.get("id")}
    catalog = common.build_role_catalog(app)
    summary = _job_summary(job, projects_by_id, catalog, [], include_recent_runs=0)
    summary["accepts_external_policy"] = job.get("acceptsExternalPolicy")
    return summary


def create_scheduled_job(ctx, control_dir, arguments, timeout=40.0):
    common = _common()
    allowed_keys = {
        "name", "project", "prompt", "rule", "time_zone",
        "engine", "model", "effort", "enabled", "browser_session_import",
    }
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")

    name = arguments.get("name")
    project = arguments.get("project")
    prompt = arguments.get("prompt")
    rule = arguments.get("rule")
    time_zone = arguments.get("time_zone")
    engine = arguments.get("engine", "codex")
    model = arguments.get("model")
    effort = arguments.get("effort")
    enabled = arguments.get("enabled", False)
    browser_import = arguments.get("browser_session_import")

    if not isinstance(name, str) or not name.strip() or len(name.strip()) > 120 or any(ord(c) < 32 for c in name.strip()):
        raise ValueError("name must be a non-empty string (<= 120 chars) / name должен быть непустой строкой (<= 120 символов)")
    if not isinstance(project, str) or not project.strip():
        raise ValueError("project is required / Параметр project обязателен")
    if not isinstance(prompt, str) or not prompt.strip():
        raise ValueError("prompt is required / Параметр prompt обязателен")
    if not isinstance(rule, str) or not rule.strip():
        raise ValueError("rule is required / Параметр rule обязателен")
    if not isinstance(time_zone, str) or not time_zone.strip():
        raise ValueError("time_zone is required / Параметр time_zone обязателен")
    if not isinstance(engine, str) or engine not in KNOWN_ENGINES:
        raise ValueError(f"engine must be one of {', '.join(KNOWN_ENGINES)}")
    if not isinstance(model, str) or not model.strip() or len(model.strip()) > 128 or model != model.strip() or any(ord(c) < 32 for c in model):
        raise ValueError("model must be a valid non-empty string / model должен быть непустой строкой")
    if not isinstance(effort, str) or effort not in KNOWN_EFFORTS:
        raise ValueError(f"effort must be one of {', '.join(KNOWN_EFFORTS)}")
    if not isinstance(enabled, bool):
        raise ValueError("enabled must be a boolean / enabled должен быть boolean")
    validated_browser_import = _validate_browser_session_import(browser_import) if browser_import is not None else None

    _, catalog_reply = _send_schedule_control(control_dir, {"operation": "catalog"}, timeout=timeout)
    catalog_projects = (catalog_reply.get("catalog") or {}).get("projects") or []
    project_id = _resolve_catalog_project_id(ctx, catalog_projects, project)
    existing_ids = {str(j.get("id", "")).upper() for j in (catalog_reply.get("jobs") or []) if isinstance(j, dict)}

    create_request = {
        "name": name.strip(),
        "prompt": prompt,
        "engine": engine,
        "projectID": project_id,
        "schedule": {"rule": rule.strip(), "timeZone": time_zone.strip()},
        "model": model,
        "effort": effort,
    }
    if enabled:
        create_request["enabled"] = True

    request_id, create_reply = _send_schedule_control(
        control_dir,
        {"operation": "create", "createRequest": create_request},
        timeout=timeout,
    )
    jobs_after = create_reply.get("jobs") or []
    created_job = next(
        (j for j in jobs_after if isinstance(j, dict) and str(j.get("id", "")).upper() not in existing_ids),
        None,
    )
    if created_job is None:
        created_job = next(
            (j for j in reversed(jobs_after) if isinstance(j, dict) and j.get("name") == name.strip()),
            None,
        )
    if created_job is None:
        raise RuntimeError(
            f"Job created (request {request_id}) but could not be located in reply / "
            f"Задача создана (запрос {request_id}), но не найдена в ответе"
        )

    final_job = created_job
    if validated_browser_import is not None:
        try:
            request_id, import_reply = _send_schedule_control(
                control_dir,
                {
                    "operation": "browser-import",
                    "expected": created_job,
                    "browserSessionImport": validated_browser_import,
                },
                timeout=timeout,
            )
            created_id = str(created_job.get("id", "")).upper()
            final_job = next(
                (j for j in (import_reply.get("jobs") or []) if isinstance(j, dict) and str(j.get("id", "")).upper() == created_id),
                created_job,
            )
        except Exception as exc:
            created_id = str(created_job.get("id", ""))
            raise RuntimeError(
                f"Job {created_id} was created, but setting browser_session_import failed: {exc}. "
                f"Do not call create_scheduled_job again; use update_scheduled_job with id={created_id}. / "
                f"Задача {created_id} создана, но настройка browser_session_import не удалась: {exc}. "
                f"Не создавай задачу повторно; используй update_scheduled_job с id={created_id}."
            ) from None

    return common.sanitize_output({
        "status": "created",
        "as_of": common.as_of_now(),
        "request_id": request_id,
        "job": _mutation_job_view(ctx, final_job),
    })


def update_scheduled_job(ctx, control_dir, arguments, timeout=40.0):
    common = _common()
    allowed_keys = {
        "id", "name", "prompt", "rule", "time_zone",
        "engine", "model", "effort", "enabled", "accept_external_policy",
        "browser_session_import", "clear_browser_session_import",
    }
    if set(arguments) - allowed_keys:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")

    query = arguments.get("id")
    if not isinstance(query, str) or not query.strip():
        raise ValueError("id is required / Параметр id обязателен")

    name = arguments.get("name")
    prompt = arguments.get("prompt")
    rule = arguments.get("rule")
    time_zone = arguments.get("time_zone")
    engine = arguments.get("engine")
    model = arguments.get("model")
    effort = arguments.get("effort")
    enabled = arguments.get("enabled")
    accept_external_policy = arguments.get("accept_external_policy")
    browser_import = arguments.get("browser_session_import")
    clear_browser_import = arguments.get("clear_browser_session_import")

    if browser_import is not None and clear_browser_import is True:
        raise ValueError("Specify either browser_session_import or clear_browser_session_import, not both")
    if clear_browser_import is not None and not isinstance(clear_browser_import, bool):
        raise ValueError("clear_browser_session_import must be a boolean")
    validated_browser_import = _validate_browser_session_import(browser_import) if browser_import is not None else None

    if name is not None:
        if not isinstance(name, str) or not name.strip() or len(name.strip()) > 120 or any(ord(c) < 32 for c in name.strip()):
            raise ValueError("name must be a non-empty string (<= 120 chars)")
    if prompt is not None and (not isinstance(prompt, str) or not prompt.strip()):
        raise ValueError("prompt must be a non-empty string")
    if rule is not None and (not isinstance(rule, str) or not rule.strip()):
        raise ValueError("rule must be a non-empty string")
    if time_zone is not None and (not isinstance(time_zone, str) or not time_zone.strip()):
        raise ValueError("time_zone must be a non-empty string")
    if (model is None) != (effort is None):
        raise ValueError("Specify model and effort together / Укажи model и effort вместе")
    if engine is not None:
        if not isinstance(engine, str) or engine not in KNOWN_ENGINES:
            raise ValueError(f"engine must be one of {', '.join(KNOWN_ENGINES)}")
        if model is None:
            raise ValueError("engine requires model and effort / engine требует model и effort")
    if model is not None:
        if not isinstance(model, str) or not model.strip() or len(model.strip()) > 128 or model != model.strip() or any(ord(c) < 32 for c in model):
            raise ValueError("model must be a valid non-empty string")
    if effort is not None and (not isinstance(effort, str) or effort not in KNOWN_EFFORTS):
        raise ValueError(f"effort must be one of {', '.join(KNOWN_EFFORTS)}")
    if enabled is not None and not isinstance(enabled, bool):
        raise ValueError("enabled must be a boolean")
    if accept_external_policy is not None and not isinstance(accept_external_policy, bool):
        raise ValueError("accept_external_policy must be a boolean")

    has_update = any(
        value is not None
        for value in (name, prompt, rule, time_zone, engine, model, effort, enabled, accept_external_policy)
    )
    has_browser_import = validated_browser_import is not None or clear_browser_import is True
    if not has_update and not has_browser_import:
        raise ValueError("No change specified / Не указано изменение")

    _, list_reply = _send_schedule_control(control_dir, {"operation": "list"}, timeout=timeout)
    jobs = list_reply.get("jobs") or []
    current_job = common.find_job(jobs, query)
    job_id = str(current_job.get("id", "")).upper()

    request_id = None
    if has_update:
        req = {"operation": "update", "expected": current_job}
        if name is not None:
            req["name"] = name.strip()
        if prompt is not None:
            req["prompt"] = prompt
        if rule is not None or time_zone is not None:
            current_schedule = current_job.get("schedule") or {}
            if current_schedule.get("once") is not None:
                raise ValueError("A one-time task can only be changed in the editor / Разовое задание меняется только в редакторе")
            req["schedule"] = {
                "rule": rule.strip() if rule is not None else current_schedule.get("rule", ""),
                "timeZone": time_zone.strip() if time_zone is not None else current_schedule.get("timeZone", ""),
            }
        if engine is not None:
            req["engine"] = engine
        if model is not None:
            req["model"] = model
            req["effort"] = effort
        if enabled is not None:
            req["enabled"] = enabled
        if accept_external_policy is not None:
            req["acceptExternalPolicy"] = accept_external_policy
        request_id, update_reply = _send_schedule_control(control_dir, req, timeout=timeout)
        current_job = next(
            (j for j in (update_reply.get("jobs") or []) if isinstance(j, dict) and str(j.get("id", "")).upper() == job_id),
            current_job,
        )

    if has_browser_import:
        req = {"operation": "browser-import", "expected": current_job}
        if validated_browser_import is not None:
            req["browserSessionImport"] = validated_browser_import
        else:
            req["clearBrowserSessionImport"] = True
        request_id, import_reply = _send_schedule_control(control_dir, req, timeout=timeout)
        current_job = next(
            (j for j in (import_reply.get("jobs") or []) if isinstance(j, dict) and str(j.get("id", "")).upper() == job_id),
            current_job,
        )

    return common.sanitize_output({
        "status": "updated",
        "as_of": common.as_of_now(),
        "request_id": request_id,
        "job": _mutation_job_view(ctx, current_job),
    })

