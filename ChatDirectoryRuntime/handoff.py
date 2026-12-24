"""App-owned handoff and handoff-plan tools (`list_projects`, `prepare_handoff`, `create_handoff_plan`, `complete_handoff_step`).

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
Does not depend on `_common.py` so handoff tools remain autonomous.
"""
import sys

sys.dont_write_bytecode = True

import contextlib
import fcntl
import hashlib
import json
import os
import re
import sqlite3
import tempfile
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path

CHAT_ID = re.compile(r"(?:web:)?[A-Za-z0-9-]{1,100}")

def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def connect(path):
    resolved = os.path.realpath(str(path))
    uri = Path(resolved).as_uri() + "?mode=ro"
    connection = sqlite3.connect(uri, uri=True, timeout=5)
    try:
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA query_only = ON")
        connection.execute("PRAGMA data_version").fetchone()
        return connection
    except sqlite3.Error as exc:
        with contextlib.suppress(Exception):
            connection.close()
        if "unable to open" in str(exc).lower() and not os.path.exists(resolved + "-shm"):
            wal = resolved + "-wal"
            try:
                wal_empty = (not os.path.exists(wal)) or os.stat(wal).st_size == 0
                with open(resolved, "rb") as handle:
                    hdr = handle.read(20)
            except OSError:
                wal_empty, hdr = False, b""
            if wal_empty and len(hdr) == 20 and hdr[:16] == b"SQLite format 3\x00" and hdr[18] == 2 and hdr[19] == 2:
                connection = sqlite3.connect(uri + "&immutable=1", uri=True, timeout=5)
                connection.row_factory = sqlite3.Row
                connection.execute("PRAGMA query_only = ON")
                return connection
        raise


def state_value(root, key):
    try:
        with contextlib.closing(connect(os.path.join(str(root), "metadata.sqlite"))) as db:
            row = db.execute("SELECT value FROM state WHERE key = ?", [key]).fetchone()
    except sqlite3.Error:
        return None
    try:
        return json.loads(row["value"]) if row else None
    except ValueError:
        return None


HANDOFF_MAX_TITLE = 160
HANDOFF_MAX_PROMPT_BYTES = 65536
HANDOFF_MAX_PENDING_PER_CHAT = 10
HANDOFF_PLAN_MAX_MODEL_BYTES = 128
HANDOFF_PLAN_MAX_EFFORT_BYTES = 32
HANDOFF_LAST_NS = 0

def handoff_available(options):
    return bool(getattr(options, "handoff_inbox", None) and options.chat and CHAT_ID.fullmatch(options.chat)
                and (options.snapshot or options.root))


def available_projects(options):
    if options.root:
        app = state_value(options.root, "app")
        if isinstance(app, dict) and isinstance(app.get("projects"), list):
            items = []
            for entry in app["projects"]:
                if isinstance(entry, dict) and not entry.get("removed") and entry.get("id") and entry.get("name"):
                    item = {"id": str(entry["id"]), "name": str(entry["name"])}
                    if entry.get("hidden"):
                        item["hidden"] = True
                    items.append(item)
            return items
    if options.snapshot:
        snapshot = load(options.snapshot)
        if isinstance(snapshot, dict) and isinstance(snapshot.get("projects"), list):
            items = []
            for entry in snapshot["projects"]:
                if isinstance(entry, dict) and entry.get("id") and entry.get("name"):
                    item = {"id": str(entry["id"]), "name": str(entry["name"])}
                    if entry.get("hidden"):
                        item["hidden"] = True
                    items.append(item)
            return items
    return []


def list_projects(options, arguments):
    if arguments:
        raise ValueError("No arguments are accepted / Аргументы не принимаются")
    return {"projects": available_projects(options)}


def _split_model_effort(model, effort):
    """`<model>:<effort>` carries an effort; an explicit effort wins."""
    if model and ":" in model:
        head, tail = model.rsplit(":", 1)
        model, effort = head.strip() or None, effort or tail.strip() or None
    return model, effort


def _normalize_effort(effort):
    lowered = effort.strip().lower()
    return "xhigh" if lowered in ("x-high", "extra", "extra-high", "extra_high") else lowered


def _match_model(providers, raw):
    """Provider and model ID of a name or alias; the ID is None when only the provider is recognized."""
    candidates, token = providers, raw
    if "/" in raw:
        prefix, token = (part.strip() for part in raw.split("/", 1))
        candidates = [p for p in providers if prefix.lower() in p["names"]]
    key = token.lower()
    if not key:
        return None, None
    for provider in candidates:
        listed = {m["id"].lower(): m["id"] for m in provider["models"]}
        # Codex lists nothing until it connects, so an alias is trusted there and the connection problem is reported.
        if key in provider["aliases"]:
            return provider, provider["aliases"][key]
        if key in listed:
            return provider, listed[key]
    for provider in candidates:
        if provider.get("modelPrefix") and key.startswith(provider["modelPrefix"]):
            return provider, None
    return None, None


def _selection_issue(code, english, russian):
    return {"selection_issue_code": code, "selection_issue": f"{english} / {russian}"}


def _provider_issue(provider):
    name = provider["name"]
    if not provider["installed"]:
        return _selection_issue("providerNotInstalled", f"{name} is not installed", f"{name} не установлен")
    if not provider["connected"]:
        return _selection_issue("providerNotConnected", f"{name} is not connected or not signed in",
                                f"{name} не подключён или в нём не выполнен вход")
    return None


def _source_chat_choice(app, chat_id):
    """Provider ID, model and effort of the calling chat."""
    for chat in (app.get("chats") or []) if isinstance(app, dict) else []:
        if isinstance(chat, dict) and chat.get("id") == chat_id:
            session = chat.get("nativeSession")
            connection = session.get("connection") if isinstance(session, dict) else None
            agent = connection.get("agent") if isinstance(connection, dict) else None
            if isinstance(agent, dict):
                agent = agent.get("rawValue")
            return agent, chat.get("model") or "", chat.get("effort") or ""
    return None, "", ""


def _resolve_selection(options, project_id, raw_model, raw_effort, app=None, snapshot=None, remembers_chat=True):
    """What the card preselects, resolved against the app's snapshot the way `DeskModel.resolveSuggestedHandoffSelection` does."""
    snapshot = snapshot if snapshot is not None else (load(options.snapshot) if options.snapshot else None)
    snapshot = snapshot if isinstance(snapshot, dict) else {}
    providers = snapshot.get("handoffProviders") or []
    model, effort = _split_model_effort(raw_model, raw_effort)
    effort = _normalize_effort(effort) if effort else None
    result = {"provider": None, "provider_id": None, "model": model, "model_title": model, "effort": effort,
              "selection_source": "requested" if model or effort else "default"}
    if not providers:
        return result
    project = next((p for p in snapshot.get("projects") or [] if str(p.get("id")).lower() == str(project_id).lower()), {})
    default_id = snapshot.get("defaultHandoffProvider")
    if model:
        provider, matched = _match_model(providers, model)
        if provider is None:
            aliases = ", ".join(sorted({a for p in providers for a in p["aliases"] if a.isalpha()}))
            return {**result, **_selection_issue("unknownModel", f"Unknown model '{model}'. Known names: {aliases}",
                                                 f"Неизвестная модель «{model}». Известные имена: {aliases}")}
        result.update(provider=provider["name"], provider_id=provider["id"])
        issue = _provider_issue(provider)
        if issue is None and matched is None:
            issue = _selection_issue("unknownModel", f"{provider['name']} has no model '{model}'",
                                     f"У {provider['name']} нет модели «{model}»")
        if matched is None:
            return {**result, **(issue or {})}
        model = matched
    else:
        provider = next((p for p in providers if p["id"] == default_id), None)
        if provider is None:
            return result
        result.update(provider=provider["name"], provider_id=provider["id"])
        source_id, chat_model, chat_effort = None, "", ""
        if remembers_chat:
            if app is None and options.root:
                app = state_value(options.root, "app")
            source_id, chat_model, chat_effort = _source_chat_choice(app, options.chat)
        issue = _provider_issue(provider) if effort else None
        if source_id == provider["id"] and any(m["id"] == chat_model for m in provider["models"]):
            model = chat_model
            if not effort:
                result["selection_source"] = "source_chat"
                listed = next(m for m in provider["models"] if m["id"] == model)["efforts"]
                result["effort"] = chat_effort if chat_effort in listed else None
        else:
            model = (project.get("defaultModels") or {}).get(provider["id"])
            if not effort:
                result["selection_source"] = "project_default"
    entry = next((m for m in provider["models"] if m["id"] == model), None)
    result.update(model=model, model_title=entry["title"] if entry else model)
    if issue is None and raw_model and entry is None:
        issue = _selection_issue("modelUnavailable", f"{model} is not available in {provider['name']}",
                                 f"Модель {model} недоступна в {provider['name']}")
    efforts = entry["efforts"] if entry else []
    if issue is None and effort and effort not in efforts:
        supported = ", ".join(efforts) or "-"
        issue = _selection_issue("unsupportedEffort", f"Effort '{effort}' is not supported for {model}. Supported: {supported}",
                                 f"Уровень «{effort}» не поддерживается для {model}. Доступны: {supported}")
    if result["effort"] is None and efforts:
        default_effort = (project.get("defaultEfforts") or {}).get(provider["id"])
        result["effort"] = default_effort if default_effort in efforts else None
    return {**result, **(issue or {})}


def _resolve_step_selections(options, steps, app):
    snapshot = (load(options.snapshot) if options.snapshot else None) or {}
    return [_resolve_selection(options, step["targetProjectID"], step.get("model"), step.get("effort"), app, snapshot) for step in steps]


def _next_step_selection(options, step, control, app):
    if step is None:
        return {}
    chosen = {}
    for key in ("approvedSteps", "stepOverrides"):
        values = control.get(key)
        entry = next((v for k, v in values.items() if k.lower() == str(step["id"]).lower()), None) if isinstance(values, dict) else None
        if isinstance(entry, dict):
            chosen[key] = entry
    override, approved = chosen.get("stepOverrides", {}), chosen.get("approvedSteps")
    model, effort = _split_model_effort(step.get("model"), step.get("effort"))
    if approved is not None:
        model, effort = approved.get("model"), approved.get("effort")
    if override.get("hasModelOverride"):
        model = override.get("model")
    if override.get("hasEffortOverride"):
        effort = override.get("effort")
    selection = _resolve_selection(options, step["targetProjectID"], model, effort, app, remembers_chat=approved is None and not override)
    if approved is not None or override.get("hasModelOverride") or override.get("hasEffortOverride"):
        selection["selection_source"] = "user"
    return {"next_step_" + key: value for key, value in selection.items()}


def prepare_handoff(options, arguments):
    if not handoff_available(options):
        raise ValueError("Handoff is unavailable in this chat / Хендофф недоступен в этом чате")
    if arguments.keys() - {"project", "title", "prompt", "worktree", "model", "effort"}:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    raw_project = arguments.get("project")
    raw_title = arguments.get("title")
    raw_prompt = arguments.get("prompt")
    worktree = arguments.get("worktree", False)
    if not isinstance(raw_project, str) or not raw_project.strip():
        raise ValueError("Project name or ID is required / Укажи имя или ID проекта")
    if not isinstance(raw_title, str) or not raw_title.strip():
        raise ValueError("Title is required / Укажи заголовок")
    if not isinstance(raw_prompt, str) or not raw_prompt.strip():
        raise ValueError("Prompt is required / Укажи текст хендоффа")
    if not isinstance(worktree, bool):
        raise ValueError("worktree must be a boolean / Параметр worktree должен быть boolean")
    model = _sanitize_optional_single_line(arguments.get("model"), HANDOFF_PLAN_MAX_MODEL_BYTES, "model")
    effort = _sanitize_optional_single_line(arguments.get("effort"), HANDOFF_PLAN_MAX_EFFORT_BYTES, "effort")
    target = raw_project.strip()
    title = raw_title.strip()
    prompt = raw_prompt.strip()
    if len(title) > HANDOFF_MAX_TITLE:
        raise ValueError(f"Title is too long (max {HANDOFF_MAX_TITLE} characters) / Заголовок слишком длинный (макс. {HANDOFF_MAX_TITLE} символов)")
    if len(prompt.encode("utf-8")) > HANDOFF_MAX_PROMPT_BYTES:
        raise ValueError("Handoff prompt is too large (max 64 KiB) / Текст хендоффа слишком большой (макс. 64 КиБ)")
    projects = available_projects(options)
    target_lower = target.lower()
    by_id = [p for p in projects if p["id"].lower() == target_lower]
    by_name = [p for p in projects if p["name"].lower() == target_lower]
    if len(by_id) == 1:
        matched = by_id[0]
    elif len(by_name) == 1:
        matched = by_name[0]
    elif len(by_name) > 1:
        ids = ", ".join(f"{p['name']} ({p['id']})" for p in by_name)
        raise ValueError(f"Project name is ambiguous; pass a project ID from list_projects: {ids} / Имя проекта неоднозначно; передай ID из list_projects: {ids}")
    else:
        names = ", ".join(p["name"] for p in projects) or "(none)"
        raise ValueError(f"Unknown project '{target}'. Use list_projects; available: {names} / Неизвестный проект '{target}'. Доступные проекты: {names}")
    inbox = Path(options.handoff_inbox)
    if inbox.is_symlink():
        raise ValueError("Invalid handoff inbox / Недопустимая папка хендоффов")
    os.makedirs(inbox, mode=0o700, exist_ok=True)
    if inbox.is_symlink() or not inbox.is_dir():
        raise ValueError("Invalid handoff inbox / Недопустимая папка хендоффов")
    pending_for_chat = 0
    for entry in inbox.iterdir():
        if entry.name.startswith(".") or entry.suffix != ".json" or entry.is_symlink() or not entry.is_file():
            continue
        existing = load(entry)
        if isinstance(existing, dict) and existing.get("sourceChatID") == options.chat:
            pending_for_chat += 1
    if pending_for_chat >= HANDOFF_MAX_PENDING_PER_CHAT:
        raise ValueError(f"Too many pending handoffs for this chat (max {HANDOFF_MAX_PENDING_PER_CHAT}) / Слишком много неподтверждённых хендоффов в этом чате (макс. {HANDOFF_MAX_PENDING_PER_CHAT})")
    global HANDOFF_LAST_NS
    now_ns = max(time.time_ns(), HANDOFF_LAST_NS + 1)
    HANDOFF_LAST_NS = now_ns
    proposal_id = f"{now_ns}-{uuid.uuid4()}"
    payload = {
        "version": 1,
        "id": proposal_id,
        "sourceChatID": options.chat,
        "targetProjectID": matched["id"],
        "targetProjectName": matched["name"],
        "title": title,
        "prompt": prompt,
        "useWorktree": worktree,
        "createdAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    if model is not None:
        payload["model"] = model
    if effort is not None:
        payload["effort"] = effort
    encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    temp_path = inbox / f".{proposal_id}.tmp"
    final_path = inbox / f"{proposal_id}.json"
    descriptor = os.open(temp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(encoded)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_path, final_path)
    except OSError:
        with contextlib.suppress(OSError):
            os.unlink(temp_path)
        raise
    return {
        "prepared": True,
        "proposal_id": proposal_id,
        "target_project": matched["name"],
        "target_project_id": matched["id"],
        "title": title,
        "worktree": worktree,
        **_resolve_selection(options, matched["id"], model, effort),
        "parent_chat_reference": "switchboard-chat:" + options.chat,
        "status": "awaiting_user_confirmation",
        "message": "Handoff card added to this chat. Nothing has been launched yet; wait for the user to confirm. / "
                   "Карточка хендоффа показана в этом чате. Новый чат ещё не запущен; жди подтверждения пользователя.",
    }


HANDOFF_PLAN_MAX_FILE_BYTES = 1_048_576
HANDOFF_PLAN_MAX_TITLE_BYTES = 240
HANDOFF_PLAN_MAX_DOC_PATH_BYTES = 512
HANDOFF_PLAN_MAX_SHARED_CONTEXT_BYTES = 8_192
HANDOFF_PLAN_MAX_PROMPT_BYTES = 16_384
HANDOFF_PLAN_MAX_ACCEPTANCE_BYTES = 4_096
HANDOFF_PLAN_MAX_SUMMARY_BYTES = 2_048
HANDOFF_PLAN_MAX_NOTES_BYTES = 4_096
HANDOFF_PLAN_MAX_STEPS = 15
HANDOFF_PLAN_MAX_ACTIVE_PER_CHAT = 10
HANDOFF_PLAN_STEP_RESERVE_BYTES = 12_800
COMMIT_SHA_HEX_RE = re.compile(r"^[0-9a-fA-F]{7,64}$")
COMMIT_REF_RE = re.compile(r"^[A-Za-z0-9._/-]{1,64}$")


def handoff_plans_available(options):
    return bool(getattr(options, "handoff_plans", None) and handoff_available(options) and options.root)


def _normalize_uuid(raw):
    if not isinstance(raw, str):
        return None
    try:
        return str(uuid.UUID(raw.strip())).lower()
    except ValueError:
        return None


def _deterministic_proposal_id(plan_id, step_id):
    plan_hex = re.sub(r"[^0-9a-f]", "", plan_id.lower())[:12]
    step_hex = re.sub(r"[^0-9a-f]", "", step_id.lower())[:12]
    return f"hp-{plan_hex}-{step_hex}"


def _sanitize_single_line(raw, max_bytes, field_name):
    if not isinstance(raw, str) or any(ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        raise ValueError(f"Invalid {field_name} / Недопустимое поле {field_name}")
    cleaned = raw.strip()
    if not cleaned or len(cleaned.encode("utf-8")) > max_bytes:
        raise ValueError(f"Invalid {field_name} (1..{max_bytes} UTF-8 bytes) / Недопустимое поле {field_name}")
    return cleaned


def _sanitize_optional_single_line(raw, max_bytes, field_name):
    if raw is None:
        return None
    if not isinstance(raw, str) or any(ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        raise ValueError(f"Invalid {field_name} / Недопустимое поле {field_name}")
    cleaned = raw.strip()
    if not cleaned:
        return None
    if len(cleaned.encode("utf-8")) > max_bytes:
        raise ValueError(f"Invalid {field_name} (<= {max_bytes} UTF-8 bytes) / Недопустимое поле {field_name}")
    return cleaned


def _sanitize_multi_line(raw, max_bytes, field_name, required=True):
    if raw is None:
        if required:
            raise ValueError(f"{field_name} is required / Поле {field_name} обязательно")
        return None
    if not isinstance(raw, str):
        raise ValueError(f"Invalid {field_name} / Недопустимое поле {field_name}")
    normalized = raw.replace("\r\n", "\n").replace("\r", "\n")
    if any((ord(ch) < 32 and ch not in ("\n", "\t")) or ord(ch) == 127 for ch in normalized):
        raise ValueError(f"Invalid control characters in {field_name} / Недопустимые управляющие символы в {field_name}")
    cleaned = normalized.strip()
    if not cleaned:
        if required:
            raise ValueError(f"{field_name} is required / Поле {field_name} обязательно")
        return None
    if len(cleaned.encode("utf-8")) > max_bytes:
        raise ValueError(f"{field_name} exceeds {max_bytes} UTF-8 bytes / Поле {field_name} превышает {max_bytes} байт")
    return cleaned


def _sanitize_document_path(raw):
    if raw is None:
        return None
    cleaned = _sanitize_single_line(raw, HANDOFF_PLAN_MAX_DOC_PATH_BYTES, "document_path")
    if cleaned.startswith("/") or cleaned.startswith("~") or "\\" in cleaned:
        raise ValueError("Invalid document_path: must be repository-relative / Недопустимый document_path: путь должен быть относительным")
    if any(part == ".." for part in cleaned.split("/")):
        raise ValueError("Invalid document_path: '..' is forbidden / Недопустимый document_path: сегмент '..' запрещён")
    return cleaned


def _sanitize_commit_sha(raw):
    if raw is None:
        return None
    cleaned = _sanitize_single_line(raw, 64, "commit_sha")
    if cleaned.startswith("-") or cleaned.startswith("/") or cleaned.endswith("/") or ".." in cleaned:
        raise ValueError("Invalid commit_sha / Недопустимый commit_sha")
    if not (COMMIT_SHA_HEX_RE.fullmatch(cleaned) or COMMIT_REF_RE.fullmatch(cleaned)):
        raise ValueError("Invalid commit_sha / Недопустимый commit_sha")
    return cleaned


def _resolve_project(raw_project, projects):
    if not isinstance(raw_project, str) or not raw_project.strip():
        raise ValueError("Project name or ID is required / Укажи имя или ID проекта")
    target = raw_project.strip()
    target_lower = target.lower()
    by_id = [p for p in projects if p["id"].lower() == target_lower]
    by_name = [p for p in projects if p["name"].lower() == target_lower]
    if len(by_id) == 1:
        return by_id[0]
    if len(by_name) == 1:
        return by_name[0]
    if len(by_name) > 1:
        ids = ", ".join(f"{p['name']} ({p['id']})" for p in by_name)
        raise ValueError(f"Project name is ambiguous; pass a project ID from list_projects: {ids} / Имя проекта неоднозначно; передай ID из list_projects: {ids}")
    names = ", ".join(p["name"] for p in projects) or "(none)"
    raise ValueError(f"Unknown project '{target}'. Use list_projects; available: {names} / Неизвестный проект '{target}'. Доступные проекты: {names}")


def _ensure_owner_dir(path_obj, label):
    if path_obj.is_symlink():
        raise ValueError(f"Invalid {label} / Недопустимая папка {label}")
    os.makedirs(path_obj, mode=0o700, exist_ok=True)
    if path_obj.is_symlink() or not path_obj.is_dir():
        raise ValueError(f"Invalid {label} / Недопустимая папка {label}")


def _atomic_write_json(target_path, encoded_bytes):
    temp_path = target_path.parent / f".{target_path.name}.{uuid.uuid4().hex[:8]}.tmp"
    descriptor = os.open(temp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(encoded_bytes)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_path, target_path)
    except OSError:
        with contextlib.suppress(OSError):
            os.unlink(temp_path)
        raise


@contextlib.contextmanager
def _exclusive_file_lock(lock_path):
    descriptor = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        yield
    finally:
        with contextlib.suppress(OSError):
            fcntl.flock(descriptor, fcntl.LOCK_UN)
        with contextlib.suppress(OSError):
            os.close(descriptor)


def _count_pending_handoffs(inbox, chat_id, exclude_id=None):
    count = 0
    for entry in inbox.iterdir():
        if entry.name.startswith(".") or entry.suffix != ".json" or entry.is_symlink() or not entry.is_file():
            continue
        if exclude_id and entry.stem == exclude_id:
            continue
        existing = load(entry)
        if isinstance(existing, dict) and existing.get("sourceChatID") == chat_id:
            count += 1
    return count


def _lookup_plan_control(app, plan_id):
    controls = app.get("handoffPlanControls")
    if not isinstance(controls, dict):
        return {}
    if plan_id in controls and isinstance(controls[plan_id], dict):
        return controls[plan_id]
    for key, value in controls.items():
        if isinstance(key, str) and key.lower() == plan_id and isinstance(value, dict):
            return value
    return {}


def _plan_is_finished(plan, control):
    if control.get("cancelledAt") is not None:
        return True
    manual = {k.lower() for k in (control.get("manualStepCompletions") or {}).keys() if isinstance(k, str)}
    skipped = {k.lower() for k in (control.get("skippedStepIDs") or []) if isinstance(k, str)}
    for step in plan.get("steps") or []:
        sid = str(step.get("id") or "").lower()
        if step.get("status") != "completed" and sid not in manual and sid not in skipped:
            return False
    return True


def _build_plan_proposal(plan_id, step, step_position, total_steps, source_chat_id, created_at):
    proposal_id = _deterministic_proposal_id(plan_id, step["id"])
    card_title = step["title"][:HANDOFF_MAX_TITLE]
    selection = {key: step[key] for key in ("model", "effort") if step.get(key)}
    return {
        **selection,
        "version": 1,
        "id": proposal_id,
        "sourceChatID": source_chat_id,
        "targetProjectID": step["targetProjectID"],
        "targetProjectName": step["targetProjectName"],
        "title": card_title,
        "prompt": step["prompt"],
        "useWorktree": bool(step.get("useWorktree", False)),
        "createdAt": created_at,
        "planID": plan_id,
        "stepID": step["id"],
        "stepPosition": step_position,
        "totalSteps": total_steps,
    }


def _json_type_name(value):
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, (int, float)):
        return "number"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "array"
    if isinstance(value, dict):
        return "object"
    return type(value).__name__


def _extract_handoff_plan_steps(arguments):
    has_steps = "steps" in arguments
    has_steps_json = "steps_json" in arguments
    if has_steps and has_steps_json:
        raise ValueError(
            "Provide either steps or steps_json, not both "
            "/ Передайте либо steps, либо steps_json, но не оба параметра"
        )
    if not has_steps and not has_steps_json:
        raise ValueError(
            "Either steps or steps_json is required "
            "/ Требуется передать steps или steps_json"
        )
    if has_steps_json:
        raw_json = arguments.get("steps_json")
        if not isinstance(raw_json, str) or not raw_json.strip():
            actual = _json_type_name(raw_json)
            raise ValueError(
                f"steps_json must be a non-empty JSON array string (got {actual}) "
                f"/ steps_json должен быть непустой JSON-строкой массива (получено: {actual})"
            )
        if len(raw_json.encode("utf-8")) > HANDOFF_PLAN_MAX_FILE_BYTES:
            raise ValueError("Handoff plan exceeds 1 MiB size budget / План хендоффов превышает лимит 1 МиБ")
        try:
            raw_steps = json.loads(raw_json)
        except json.JSONDecodeError as exc:
            raise ValueError(
                f"steps_json must be valid JSON ({exc.msg}) "
                f"/ steps_json должен быть валидным JSON ({exc.msg})"
            ) from None
        if not isinstance(raw_steps, list):
            actual = _json_type_name(raw_steps)
            raise ValueError(
                f"steps_json must decode to a JSON array of 1..{HANDOFF_PLAN_MAX_STEPS} step objects (got {actual}) "
                f"/ steps_json должен декодироваться в JSON-массив из 1..{HANDOFF_PLAN_MAX_STEPS} объектов шагов (получено: {actual})"
            )
        if not (1 <= len(raw_steps) <= HANDOFF_PLAN_MAX_STEPS):
            raise ValueError(
                f"steps_json must contain 1..{HANDOFF_PLAN_MAX_STEPS} items "
                f"/ steps_json должен содержать от 1 до {HANDOFF_PLAN_MAX_STEPS} шагов"
            )
        return raw_steps, True

    raw_steps = arguments.get("steps")
    if not isinstance(raw_steps, list):
        actual = _json_type_name(raw_steps)
        raise ValueError(
            f"steps must be an array of 1..{HANDOFF_PLAN_MAX_STEPS} step objects (got {actual}; pass steps_json as a JSON string when using call_mcp_tool) "
            f"/ steps должен быть массивом из 1..{HANDOFF_PLAN_MAX_STEPS} объектов шагов (получено: {actual}; передайте steps_json как JSON-строку при вызове через call_mcp_tool)"
        )
    if not (1 <= len(raw_steps) <= HANDOFF_PLAN_MAX_STEPS):
        raise ValueError(
            f"steps must contain 1..{HANDOFF_PLAN_MAX_STEPS} items "
            f"/ steps должен содержать от 1 до {HANDOFF_PLAN_MAX_STEPS} шагов"
        )
    return raw_steps, False


def create_handoff_plan(options, arguments):
    if not handoff_plans_available(options):
        raise ValueError("Handoff plans are unavailable in this chat / Планы хендоффов недоступны в этом чате")
    if arguments.keys() - {"title", "steps", "steps_json", "document_path", "shared_context", "skip_verify_build"}:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    title = _sanitize_single_line(arguments.get("title"), HANDOFF_PLAN_MAX_TITLE_BYTES, "title")
    document_path = _sanitize_document_path(arguments.get("document_path"))
    shared_context = _sanitize_multi_line(arguments.get("shared_context"), HANDOFF_PLAN_MAX_SHARED_CONTEXT_BYTES, "shared_context", required=False)
    plan_skip_verify_build = arguments.get("skip_verify_build", False)
    if not isinstance(plan_skip_verify_build, bool):
        raise ValueError("skip_verify_build must be boolean / skip_verify_build должен быть boolean")
    raw_steps, used_steps_json = _extract_handoff_plan_steps(arguments)

    app = state_value(options.root, "app")
    if not isinstance(app, dict):
        raise ValueError("Switchboard state is unavailable / Состояние Switchboard недоступно")
    projects = available_projects(options)
    if not projects:
        raise ValueError("No registered Switchboard projects found / Не найдены зарегистрированные проекты Switchboard")

    # Resolve documentProjectID / documentProjectName from the calling chat's project.
    doc_project_id = None
    doc_project_name = None
    for chat_entry in (app.get("chats") or []):
        if isinstance(chat_entry, dict) and chat_entry.get("id") == options.chat:
            doc_project_id = chat_entry.get("projectID")
            break
    if doc_project_id:
        for p in projects:
            if p["id"].lower() == str(doc_project_id).lower():
                doc_project_id = p["id"]
                doc_project_name = p["name"]
                break

    plan_id = str(uuid.uuid4()).lower()
    now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    steps = []
    for idx, raw_step in enumerate(raw_steps):
        if not isinstance(raw_step, dict):
            actual = _json_type_name(raw_step)
            if used_steps_json:
                raise ValueError(
                    f"Step {idx + 1} must be an object (got {actual}) "
                    f"/ Шаг {idx + 1} должен быть объектом (получено: {actual})"
                )
            raise ValueError(
                f"Step {idx + 1} must be an object (got {actual}; if your tool wrapper drops nested objects inside steps, pass steps_json as a JSON string instead) "
                f"/ Шаг {idx + 1} должен быть объектом (получено: {actual}; если обёртка инструмента сбрасывает вложенные объекты в steps, передайте steps_json как JSON-строку)"
            )
        if raw_step.keys() - {"project", "title", "prompt", "worktree", "acceptance_criteria", "model", "effort", "skip_verify_build"}:
            raise ValueError(f"Unexpected fields in step {idx + 1} / Недопустимые поля в шаге {idx + 1}")
        matched = _resolve_project(raw_step.get("project"), projects)
        step_title = _sanitize_single_line(raw_step.get("title"), HANDOFF_PLAN_MAX_TITLE_BYTES, f"steps[{idx}].title")
        step_prompt = _sanitize_multi_line(raw_step.get("prompt"), HANDOFF_PLAN_MAX_PROMPT_BYTES, f"steps[{idx}].prompt", required=True)
        worktree = raw_step.get("worktree", False)
        if not isinstance(worktree, bool):
            raise ValueError(f"steps[{idx}].worktree must be boolean / worktree должен быть boolean")
        if "skip_verify_build" in raw_step:
            step_skip_verify_build = raw_step["skip_verify_build"]
            if not isinstance(step_skip_verify_build, bool):
                raise ValueError(f"steps[{idx}].skip_verify_build must be boolean / skip_verify_build должен быть boolean")
        else:
            step_skip_verify_build = plan_skip_verify_build
        criteria = _sanitize_multi_line(raw_step.get("acceptance_criteria"), HANDOFF_PLAN_MAX_ACCEPTANCE_BYTES, f"steps[{idx}].acceptance_criteria", required=False)
        step_model = _sanitize_optional_single_line(raw_step.get("model"), HANDOFF_PLAN_MAX_MODEL_BYTES, f"steps[{idx}].model")
        step_effort = _sanitize_optional_single_line(raw_step.get("effort"), HANDOFF_PLAN_MAX_EFFORT_BYTES, f"steps[{idx}].effort")
        step_id = str(uuid.uuid4()).lower()
        step_obj = {
            "id": step_id,
            "title": step_title,
            "targetProjectID": matched["id"],
            "targetProjectName": matched["name"],
            "prompt": step_prompt,
            "useWorktree": worktree,
            "status": "staged" if idx == 0 else "pending",
        }
        if criteria is not None:
            step_obj["acceptanceCriteria"] = criteria
        if step_model is not None:
            step_obj["model"] = step_model
        if step_effort is not None:
            step_obj["effort"] = step_effort
        if step_skip_verify_build:
            step_obj["skipVerifyBuild"] = True
        if idx == 0:
            step_obj["proposalID"] = _deterministic_proposal_id(plan_id, step_id)
        steps.append(step_obj)

    plan_payload = {
        "version": 1,
        "id": plan_id,
        "sourceChatID": options.chat,
        "title": title,
        "steps": steps,
        "createdAt": now_iso,
        "updatedAt": now_iso,
    }
    if document_path is not None:
        plan_payload["documentPath"] = document_path
    if doc_project_id is not None:
        plan_payload["documentProjectID"] = doc_project_id
    if doc_project_name is not None:
        plan_payload["documentProjectName"] = doc_project_name
    if shared_context is not None:
        plan_payload["sharedContext"] = shared_context

    encoded_plan = json.dumps(plan_payload, ensure_ascii=False).encode("utf-8")
    if len(encoded_plan) + len(steps) * HANDOFF_PLAN_STEP_RESERVE_BYTES > HANDOFF_PLAN_MAX_FILE_BYTES:
        raise ValueError("Handoff plan exceeds 1 MiB size budget / План хендоффов превышает лимит 1 МиБ")

    plans_dir = Path(options.handoff_plans)
    inbox = Path(options.handoff_inbox)
    _ensure_owner_dir(plans_dir, "handoff plans directory")
    _ensure_owner_dir(inbox, "handoff inbox")

    first_proposal = _build_plan_proposal(plan_id, steps[0], 1, len(steps), options.chat, now_iso)
    encoded_proposal = json.dumps(first_proposal, ensure_ascii=False).encode("utf-8")

    create_lock = plans_dir / f".create-{options.chat}.lock"
    plan_lock = plans_dir / f"{plan_id}.lock"
    with _exclusive_file_lock(create_lock):
        # Count active plans for this chat before writing anything.
        active_plans = 0
        for entry in plans_dir.iterdir():
            if entry.name.startswith(".") or entry.suffix != ".json" or entry.is_symlink() or not entry.is_file():
                continue
            existing_plan = load(entry)
            if not isinstance(existing_plan, dict) or existing_plan.get("sourceChatID") != options.chat:
                continue
            existing_id = str(existing_plan.get("id") or "").lower()
            existing_control = _lookup_plan_control(app, existing_id)
            if not _plan_is_finished(existing_plan, existing_control):
                active_plans += 1
        if active_plans >= HANDOFF_PLAN_MAX_ACTIVE_PER_CHAT:
            raise ValueError(f"Too many active handoff plans for this chat (max {HANDOFF_PLAN_MAX_ACTIVE_PER_CHAT}) / Слишком много активных планов в этом чате (макс. {HANDOFF_PLAN_MAX_ACTIVE_PER_CHAT})")
        if _count_pending_handoffs(inbox, options.chat) >= HANDOFF_MAX_PENDING_PER_CHAT:
            raise ValueError(f"Too many pending handoffs for this chat (max {HANDOFF_MAX_PENDING_PER_CHAT}) / Слишком много неподтверждённых хендоффов в этом чате (макс. {HANDOFF_MAX_PENDING_PER_CHAT})")
        with _exclusive_file_lock(plan_lock):
            _atomic_write_json(plans_dir / f"{plan_id}.json", encoded_plan)
            _atomic_write_json(inbox / f"{first_proposal['id']}.json", encoded_proposal)

    selections = _resolve_step_selections(options, steps, app)
    return {
        "created": True,
        "plan_id": plan_id,
        "title": title,
        "step_count": len(steps),
        "first_step_id": steps[0]["id"],
        "proposal_id": first_proposal["id"],
        **selections[0],
        "steps": [{"step_id": step["id"], "title": step["title"], **selection} for step, selection in zip(steps, selections)],
        "status": "awaiting_user_confirmation",
        "message": "Handoff plan created and Step 1 card staged. Nothing has been launched yet; wait for the user to confirm. / "
                   "План хендоффов создан, карточка шага 1 показана в этом чате. Ничего не запущено; жди подтверждения пользователя.",
    }


def complete_handoff_step(options, arguments):
    if not handoff_plans_available(options):
        raise ValueError("Handoff plans are unavailable in this chat / Планы хендоффов недоступны в этом чате")
    if arguments.keys() - {"summary", "commit_sha", "next_step_notes", "plan_id"}:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    summary = _sanitize_multi_line(arguments.get("summary"), HANDOFF_PLAN_MAX_SUMMARY_BYTES, "summary", required=True)
    commit_sha = _sanitize_commit_sha(arguments.get("commit_sha"))
    next_step_notes = _sanitize_multi_line(arguments.get("next_step_notes"), HANDOFF_PLAN_MAX_NOTES_BYTES, "next_step_notes", required=False)
    requested_plan_id = None
    if arguments.get("plan_id") is not None:
        requested_plan_id = _normalize_uuid(arguments.get("plan_id"))
        if not requested_plan_id:
            raise ValueError("Invalid plan_id / Недопустимый plan_id")

    app = state_value(options.root, "app")
    if not isinstance(app, dict):
        raise ValueError("Switchboard state is unavailable / Состояние Switchboard недоступно")
    calling_chat = None
    for chat_entry in (app.get("chats") or []):
        if isinstance(chat_entry, dict) and chat_entry.get("id") == options.chat:
            calling_chat = chat_entry
            break
    if not isinstance(calling_chat, dict) or not isinstance(calling_chat.get("handoffPlanRef"), dict):
        raise ValueError("This chat is not assigned to a handoff plan step / Этот чат не привязан к шагу плана хендоффов")
    ref = calling_chat["handoffPlanRef"]
    plan_id = _normalize_uuid(ref.get("planID"))
    step_id = _normalize_uuid(ref.get("stepID"))
    if not plan_id or not step_id:
        raise ValueError("Invalid handoffPlanRef on chat / Некорректная ссылка на план хендоффов в чате")
    if requested_plan_id is not None and requested_plan_id != plan_id:
        raise ValueError("plan_id does not match this chat's assigned handoff plan / plan_id не совпадает с планом этого чата")

    control = _lookup_plan_control(app, plan_id)
    if control.get("cancelledAt") is not None:
        raise ValueError("This handoff plan was cancelled / Этот план хендоффов отменён")

    plans_dir = Path(options.handoff_plans)
    inbox = Path(options.handoff_inbox)
    _ensure_owner_dir(plans_dir, "handoff plans directory")
    _ensure_owner_dir(inbox, "handoff inbox")

    plan_path = plans_dir / f"{plan_id}.json"
    lock_path = plans_dir / f"{plan_id}.lock"
    with _exclusive_file_lock(lock_path):
        if plan_path.is_symlink() or not plan_path.is_file():
            raise ValueError("Handoff plan file not found / Файл плана хендоффов не найден")
        if plan_path.stat().st_size > HANDOFF_PLAN_MAX_FILE_BYTES:
            raise ValueError("Handoff plan file exceeds size limit / Файл плана превышает лимит размера")
        plan = load(plan_path)
        if not isinstance(plan, dict) or plan.get("version") != 1 or not isinstance(plan.get("steps"), list):
            raise ValueError("Handoff plan file is corrupted / Файл плана хендоффов повреждён")
        steps = plan["steps"]
        current_index = next((i for i, s in enumerate(steps) if isinstance(s, dict) and str(s.get("id") or "").lower() == step_id), None)
        if current_index is None:
            raise ValueError("Step not found in handoff plan / Шаг не найден в плане хендоффов")
        current_step = steps[current_index]

        manual_done = {k.lower() for k in (control.get("manualStepCompletions") or {}).keys() if isinstance(k, str)}
        skipped_ids = {k.lower() for k in (control.get("skippedStepIDs") or []) if isinstance(k, str)}
        dismissed_ids = {k.lower() for k in (control.get("dismissedStepIDs") or []) if isinstance(k, str)}
        launch_states = {str(k).lower(): str(v) for k, v in (control.get("stepLaunchStates") or {}).items()}
        launched_step_ids = set()
        for chat_entry in (app.get("chats") or []):
            if not isinstance(chat_entry, dict):
                continue
            cref = chat_entry.get("handoffPlanRef")
            if isinstance(cref, dict) and str(cref.get("planID") or "").lower() == plan_id and cref.get("stepID"):
                launched_step_ids.add(str(cref["stepID"]).lower())

        next_index = None
        for idx in range(current_index + 1, len(steps)):
            cand = steps[idx]
            cand_id = str(cand.get("id") or "").lower()
            if cand.get("status") != "completed" and cand_id not in manual_done and cand_id not in skipped_ids:
                next_index = idx
                break
        next_step = steps[next_index] if next_index is not None else None
        next_step_id = str(next_step["id"]).lower() if next_step is not None else None
        next_already_launched = bool(
            next_step_id and (
                next_step_id in launched_step_ids
                or launch_states.get(next_step_id) in ("preparing", "launching", "launched", "uncertain")
            )
        )
        next_dismissed = bool(next_step_id and next_step_id in dismissed_ids)
        det_id = _deterministic_proposal_id(plan_id, next_step_id) if next_step_id else None
        should_stage_card = bool(next_step is not None and not next_already_launched and not next_dismissed)
        now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        if current_step.get("status") == "completed":
            # Idempotent repeat call: recover missing card after a crash, but never resurrect a dismissed or launched step.
            card_staged = False
            if should_stage_card:
                card_path = inbox / f"{det_id}.json"
                if not card_path.is_file():
                    if _count_pending_handoffs(inbox, options.chat, exclude_id=det_id) >= HANDOFF_MAX_PENDING_PER_CHAT:
                        raise ValueError(f"Too many pending handoffs for this chat (max {HANDOFF_MAX_PENDING_PER_CHAT}) / Слишком много неподтверждённых хендоффов в этом чате (макс. {HANDOFF_MAX_PENDING_PER_CHAT})")
                    proposal = _build_plan_proposal(plan_id, next_step, next_index + 1, len(steps), options.chat, now_iso)
                    _atomic_write_json(card_path, json.dumps(proposal, ensure_ascii=False).encode("utf-8"))
                card_staged = True
            return {
                "completed": True,
                "already_completed": True,
                "plan_id": plan_id,
                "step_id": step_id,
                "next_step_id": next_step_id,
                "next_proposal_id": det_id if card_staged else None,
                "next_step_staged": card_staged,
                "next_step_dismissed": next_dismissed,
                "next_step_already_launched": next_already_launched,
                "plan_finished": next_step is None,
                **_next_step_selection(options, next_step, control, app),
            }

        # First completion: check pending card limit and 1 MiB plan budget BEFORE mutating plan.json.
        if should_stage_card:
            if _count_pending_handoffs(inbox, options.chat, exclude_id=det_id) >= HANDOFF_MAX_PENDING_PER_CHAT:
                raise ValueError(f"Too many pending handoffs for this chat (max {HANDOFF_MAX_PENDING_PER_CHAT}) / Слишком много неподтверждённых хендоффов в этом чате (макс. {HANDOFF_MAX_PENDING_PER_CHAT})")

        current_step["status"] = "completed"
        current_step["summary"] = summary
        if commit_sha is not None:
            current_step["commitSHA"] = commit_sha
        if next_step_notes is not None:
            current_step["nextStepNotes"] = next_step_notes
        current_step["completedAt"] = now_iso
        current_step["completedByChatID"] = options.chat

        if next_step is not None and not next_already_launched:
            next_step["status"] = "staged"
            next_step["proposalID"] = det_id
        plan["updatedAt"] = now_iso

        encoded_plan = json.dumps(plan, ensure_ascii=False).encode("utf-8")
        if len(encoded_plan) > HANDOFF_PLAN_MAX_FILE_BYTES:
            raise ValueError("Updated handoff plan exceeds 1 MiB size limit / Обновлённый план превышает лимит 1 МиБ")
        _atomic_write_json(plan_path, encoded_plan)

        if should_stage_card:
            proposal = _build_plan_proposal(plan_id, next_step, next_index + 1, len(steps), options.chat, now_iso)
            _atomic_write_json(inbox / f"{det_id}.json", json.dumps(proposal, ensure_ascii=False).encode("utf-8"))

    return {
        "completed": True,
        "already_completed": False,
        "plan_id": plan_id,
        "step_id": step_id,
        "next_step_id": next_step_id,
        "next_proposal_id": det_id if should_stage_card else None,
        "next_step_staged": should_stage_card,
        "next_step_dismissed": next_dismissed,
        "next_step_already_launched": next_already_launched,
        "plan_finished": next_step is None,
        **_next_step_selection(options, next_step, control, app),
    }
