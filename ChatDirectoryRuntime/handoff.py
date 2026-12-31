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
import subprocess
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
HANDOFF_MAX_ID_BYTES = 128
HANDOFF_CARD_ID = re.compile(r"[A-Za-z0-9_-]{1,80}")
HANDOFF_STEP_CARD_ID = re.compile(r"hp-[0-9a-f]{1,12}-[0-9a-f]{1,12}")
HANDOFF_PLAN_MAX_MODEL_BYTES = 128
HANDOFF_PLAN_MAX_EFFORT_BYTES = 32
HANDOFF_LAST_NS = 0

def handoff_available(options):
    return bool(getattr(options, "handoff_inbox", None) and options.chat and CHAT_ID.fullmatch(options.chat)
                and (options.snapshot or options.root))


def _registered_projects(options):
    """Projects the handoff tools may name. `path` is internal; `available_projects` drops it."""
    source = None
    if options.root:
        app = state_value(options.root, "app")
        if isinstance(app, dict) and isinstance(app.get("projects"), list):
            source = app["projects"]
    if source is None and options.snapshot:
        snapshot = load(options.snapshot)
        if isinstance(snapshot, dict) and isinstance(snapshot.get("projects"), list):
            source = snapshot["projects"]
    items = []
    for entry in source or []:
        if isinstance(entry, dict) and not entry.get("removed") and entry.get("id") and entry.get("name"):
            item = {"id": str(entry["id"]), "name": str(entry["name"])}
            if entry.get("hidden"):
                item["hidden"] = True
            if isinstance(entry.get("path"), str) and entry["path"]:
                item["path"] = entry["path"]
            items.append(item)
    return items


def available_projects(options):
    return [{key: value for key, value in item.items() if key != "path"} for item in _registered_projects(options)]


def list_projects(options, arguments):
    if arguments:
        raise ValueError("No arguments are accepted")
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


def _selection_issue(code, text):
    return {"selection_issue_code": code, "selection_issue": text}


def _provider_issue(provider):
    name = provider["name"]
    if not provider["installed"]:
        return _selection_issue("providerNotInstalled", f"{name} is not installed")
    if not provider["connected"]:
        return _selection_issue("providerNotConnected", f"{name} is not connected or not signed in")
    return None


def _connection_provider(connection):
    """Provider ID of a stored `AgentConnectionID`."""
    agent = connection.get("agent") if isinstance(connection, dict) else None
    return agent.get("rawValue") if isinstance(agent, dict) else agent


def _source_chat_choice(app, chat_id):
    """Provider ID, model and effort of the calling chat; empty for the coordinator, whose settings are never inherited."""
    for chat in (app.get("chats") or []) if isinstance(app, dict) else []:
        if isinstance(chat, dict) and chat.get("id") == chat_id:
            if chat.get("coordinator") is True:
                break
            session = chat.get("nativeSession")
            connection = session.get("connection") if isinstance(session, dict) else None
            return _connection_provider(connection), chat.get("model") or "", chat.get("effort") or ""
    return None, "", ""


def _resolve_selection(options, project_id, raw_model, raw_effort, app=None, snapshot=None, remembers_chat=True, provider_id=None):
    """What the card preselects, resolved against the app's snapshot the way `WorkspaceModel.resolvedHandoffProposalSelection` does.

    `provider_id` is the provider the user chose for the step; without it the project's default wins over the app's.
    """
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
    project_provider = project.get("defaultProvider")
    default_id = provider_id or project_provider or snapshot.get("defaultHandoffProvider")
    if model:
        provider, matched = _match_model(providers, model)
        if provider is None:
            aliases = ", ".join(sorted({a for p in providers for a in p["aliases"] if a.isalpha()}))
            return {**result, **_selection_issue("unknownModel", f"Unknown model '{model}'. Known names: {aliases}")}
        result.update(provider=provider["name"], provider_id=provider["id"])
        issue = _provider_issue(provider)
        if issue is None and matched is None:
            issue = _selection_issue("unknownModel", f"{provider['name']} has no model '{model}'")
        if matched is None:
            return {**result, **(issue or {})}
        model = matched
    else:
        provider = next((p for p in providers if p["id"] == default_id), None)
        if provider is None:
            return result
        result.update(provider=provider["name"], provider_id=provider["id"])
        source_id, chat_model, chat_effort = None, "", ""
        if remembers_chat and not getattr(options, "coordinator", False):
            if app is None and options.root:
                app = state_value(options.root, "app")
            source_id, chat_model, chat_effort = _source_chat_choice(app, options.chat)
        issue = _provider_issue(provider)
        if source_id == provider["id"] and any(m["id"] == chat_model for m in provider["models"]):
            model = chat_model
            if not effort:
                result["selection_source"] = "source_chat"
                listed = next(m for m in provider["models"] if m["id"] == model)["efforts"]
                result["effort"] = chat_effort if chat_effort in listed else None
        else:
            model = (project.get("defaultModels") or {}).get(provider["id"])
            if not effort:
                result["selection_source"] = "project_default" if project_provider else "app_default"
    entry = next((m for m in provider["models"] if m["id"] == model), None)
    result.update(model=model, model_title=entry["title"] if entry else model)
    if issue is None and raw_model and entry is None:
        issue = _selection_issue("modelUnavailable", f"{model} is not available in {provider['name']}")
    efforts = entry["efforts"] if entry else []
    if issue is None and effort and effort not in efforts:
        supported = ", ".join(efforts) or "-"
        issue = _selection_issue("unsupportedEffort", f"Effort '{effort}' is not supported for {model}. Supported: {supported}")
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
    provider_id = _connection_provider(override.get("agent") or (approved or {}).get("agent"))
    selection = _resolve_selection(options, step["targetProjectID"], model, effort, app,
                                   remembers_chat=approved is None and not override, provider_id=provider_id)
    if provider_id or approved is not None or override.get("hasModelOverride") or override.get("hasEffortOverride"):
        selection["selection_source"] = "user"
    return {"next_step_" + key: value for key, value in selection.items()}


def prepare_handoff(options, arguments):
    if not handoff_available(options):
        raise ValueError("Handoff is unavailable in this chat")
    if arguments.keys() - {"project", "title", "prompt", "worktree", "model", "effort", "replaces"}:
        raise ValueError("Unexpected arguments")
    raw_project = arguments.get("project")
    raw_title = arguments.get("title")
    raw_prompt = arguments.get("prompt")
    worktree = arguments.get("worktree", False)
    if not isinstance(raw_project, str) or not raw_project.strip():
        raise ValueError("Project name or ID is required")
    if not isinstance(raw_title, str) or not raw_title.strip():
        raise ValueError("Title is required")
    if not isinstance(raw_prompt, str) or not raw_prompt.strip():
        raise ValueError("Prompt is required")
    if not isinstance(worktree, bool):
        raise ValueError("worktree must be a boolean")
    model = _sanitize_optional_single_line(arguments.get("model"), HANDOFF_PLAN_MAX_MODEL_BYTES, "model")
    effort = _sanitize_optional_single_line(arguments.get("effort"), HANDOFF_PLAN_MAX_EFFORT_BYTES, "effort")
    replaces = _sanitize_optional_single_line(arguments.get("replaces"), HANDOFF_MAX_ID_BYTES, "replaces")
    target = raw_project.strip()
    title = raw_title.strip()
    prompt = raw_prompt.strip()
    if len(title) > HANDOFF_MAX_TITLE:
        raise ValueError(f"Title is too long (max {HANDOFF_MAX_TITLE} characters)")
    if len(prompt.encode("utf-8")) > HANDOFF_MAX_PROMPT_BYTES:
        raise ValueError("Handoff prompt is too large (max 64 KiB)")
    projects = _registered_projects(options)
    matched = _resolve_project(target, projects)
    inbox = Path(options.handoff_inbox)
    _ensure_owner_dir(inbox, "handoff inbox")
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
    with _exclusive_file_lock(_create_lock_path(inbox, options.chat)), _locked_replacement(options, inbox, replaces) as replaced:
        _check_pending_limit(inbox, options.chat, replaced)
        _write_replacing(inbox, replaced, proposal_id, payload)
    return {
        "prepared": True,
        "proposal_id": proposal_id,
        "target_project": matched["name"],
        "target_project_id": matched["id"],
        "title": title,
        "worktree": worktree,
        **_resolve_selection(options, matched["id"], model, effort),
        "parent_chat_reference": "switchboard-chat:" + options.chat,
        **_replacement_result(inbox, options.chat, replaced),
        "status": "awaiting_user_confirmation",
        "message": "Handoff card added to this chat. Nothing has been launched yet; " + (
            "if the user asked to do this work, call launch_handoff now with this proposal_id; if the user asked only to prepare it, leave the card."
            if getattr(options, "coordinator", False) else "wait for the user to confirm."),
    }


HANDOFF_PLAN_MAX_FILE_BYTES = 1_048_576
HANDOFF_PLAN_MAX_TITLE_BYTES = 240
HANDOFF_PLAN_MAX_DOC_PATH_BYTES = 512
HANDOFF_PLAN_MAX_SHARED_CONTEXT_BYTES = 8_192
HANDOFF_PLAN_MAX_PROMPT_BYTES = 16_384
HANDOFF_PLAN_MAX_ACCEPTANCE_BYTES = 4_096
HANDOFF_PLAN_MAX_SUMMARY_BYTES = 4_096
HANDOFF_PLAN_MAX_NOTES_BYTES = 4_096
HANDOFF_PLAN_MAX_CHANGED_FILES = 30
HANDOFF_PLAN_MAX_CHANGED_FILES_BYTES = 1_500
HANDOFF_PLAN_MAX_STEPS = 15
HANDOFF_PLAN_MAX_ACTIVE_PER_CHAT = 10
# Room for a later report: summary and notes, doubled for JSON escapes, plus the fixed fields.
HANDOFF_PLAN_STEP_RESERVE_BYTES = 16_896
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
        raise ValueError(f"Invalid {field_name}")
    cleaned = raw.strip()
    if not cleaned or len(cleaned.encode("utf-8")) > max_bytes:
        raise ValueError(f"Invalid {field_name} (1..{max_bytes} UTF-8 bytes)")
    return cleaned


def _sanitize_optional_single_line(raw, max_bytes, field_name):
    if raw is None:
        return None
    if not isinstance(raw, str) or any(ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        raise ValueError(f"Invalid {field_name}")
    cleaned = raw.strip()
    if not cleaned:
        return None
    if len(cleaned.encode("utf-8")) > max_bytes:
        raise ValueError(f"Invalid {field_name} (<= {max_bytes} UTF-8 bytes)")
    return cleaned


def _sanitize_multi_line(raw, max_bytes, field_name, required=True):
    if raw is None:
        if required:
            raise ValueError(f"{field_name} is required")
        return None
    if not isinstance(raw, str):
        raise ValueError(f"Invalid {field_name}")
    normalized = raw.replace("\r\n", "\n").replace("\r", "\n")
    if any((ord(ch) < 32 and ch not in ("\n", "\t")) or ord(ch) == 127 for ch in normalized):
        raise ValueError(f"Invalid control characters in {field_name}")
    cleaned = normalized.strip()
    if not cleaned:
        if required:
            raise ValueError(f"{field_name} is required")
        return None
    if len(cleaned.encode("utf-8")) > max_bytes:
        raise ValueError(f"{field_name} exceeds {max_bytes} UTF-8 bytes")
    return cleaned


def _sanitize_document_path(raw):
    if raw is None:
        return None
    cleaned = _sanitize_single_line(raw, HANDOFF_PLAN_MAX_DOC_PATH_BYTES, "document_path")
    if cleaned.startswith("/") or cleaned.startswith("~") or "\\" in cleaned:
        raise ValueError("Invalid document_path: must be repository-relative")
    if any(part == ".." for part in cleaned.split("/")):
        raise ValueError("Invalid document_path: '..' is forbidden")
    return cleaned


def _sanitize_commit_sha(raw):
    if raw is None:
        return None
    cleaned = _sanitize_single_line(raw, 64, "commit_sha")
    if cleaned.startswith("-") or cleaned.startswith("/") or cleaned.endswith("/") or ".." in cleaned:
        raise ValueError("Invalid commit_sha")
    if not (COMMIT_SHA_HEX_RE.fullmatch(cleaned) or COMMIT_REF_RE.fullmatch(cleaned)):
        raise ValueError("Invalid commit_sha")
    return cleaned


def _resolve_project(raw_project, projects):
    """Match UUID, canonical path, exact name, then folder name (the order of `_common.match_projects`, without substrings)."""
    if not isinstance(raw_project, str) or not raw_project.strip():
        raise ValueError("Project name or ID is required")
    target = raw_project.strip()
    target_lower = target.lower()
    path = os.path.realpath(os.path.expanduser(target)) if target.startswith(("/", "~")) else None
    tiers = (
        lambda p: p["id"].lower() == target_lower,
        lambda p: path is not None and "path" in p and os.path.realpath(p["path"]) == path,
        lambda p: p["name"].lower() == target_lower,
        lambda p: os.path.basename(p.get("path", "").rstrip("/")).lower() == target_lower,
    )
    for matches in tiers:
        found = [p for p in projects if matches(p)]
        if len(found) == 1:
            return found[0]
        if found:
            ids = ", ".join(f"{p['name']} ({p['id']})" for p in found)
            raise ValueError(f"Project name is ambiguous; pass a project ID from list_projects: {ids}")
    names = ", ".join(p["name"] for p in projects) or "(none)"
    raise ValueError(f"Unknown project '{target}'. Use list_projects; available: {names}")


def _project_has_document(project, document_path):
    """True when the repository-relative file exists inside the project folder, symlinks resolved."""
    if not project or not project.get("path"):
        return False
    root = os.path.realpath(project["path"])
    candidate = os.path.realpath(os.path.join(root, document_path))
    return candidate.startswith(root.rstrip("/") + "/") and os.path.isfile(candidate)


def _document_project(document_path, source, targets):
    """The project that holds the plan document: the source chat's, else the only target project that has the file."""
    if document_path is None or _project_has_document(source, document_path):
        return source
    holders = [p for p in {p["id"]: p for p in targets}.values() if _project_has_document(p, document_path)]
    return holders[0] if len(holders) == 1 else source


def _ensure_owner_dir(path_obj, label):
    if path_obj.is_symlink():
        raise ValueError(f"Invalid {label}")
    os.makedirs(path_obj, mode=0o700, exist_ok=True)
    if path_obj.is_symlink() or not path_obj.is_dir():
        raise ValueError(f"Invalid {label}")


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


def _open_cards(inbox, chat_id):
    """Cards of the chat that still wait for the user; a replaced card stays on disk for history but is not open."""
    cards = []
    for entry in inbox.iterdir():
        if entry.name.startswith(".") or entry.suffix != ".json" or entry.is_symlink() or not entry.is_file():
            continue
        card = load(entry)
        if isinstance(card, dict) and card.get("sourceChatID") == chat_id and card.get("replacedAt") is None:
            cards.append((entry.stem, card))
    return sorted(cards, key=lambda item: (str(item[1].get("createdAt")), item[0]))


def _check_pending_limit(inbox, chat_id, replaced=None, exclude_id=None):
    excluded = {exclude_id, *(replaced["card_ids"] if replaced else ())}
    if sum(card_id not in excluded for card_id, _ in _open_cards(inbox, chat_id)) >= HANDOFF_MAX_PENDING_PER_CHAT:
        raise ValueError(f"Too many pending handoffs for this chat (max {HANDOFF_MAX_PENDING_PER_CHAT})")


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
    return control.get("cancelledAt") is not None or not _unfinished_step_ids(plan, control)


def _unfinished_step_ids(plan, control):
    """IDs of the steps that are neither completed (by the agent or manually) nor skipped."""
    closed = {k.lower() for key in ("manualStepCompletions", "skippedStepIDs") for k in (control.get(key) or ()) if isinstance(k, str)}
    return [sid for sid, status in ((str(step.get("id") or "").lower(), step.get("status")) for step in plan.get("steps") or [])
            if status != "completed" and sid not in closed]


def _timestamp(value):
    """Unix time of a date in a plan file (ISO 8601) or in the app state (Swift's seconds since 2001)."""
    if isinstance(value, str):
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()
    return value + 978_307_200 if value is not None else None


def _plan_is_replaced(plan, control):
    """Replaced and not restored by the user since; the app records the replacement it has handled in `control.replacedAt`."""
    replaced_at = _timestamp(plan.get("replacedAt"))
    return replaced_at is not None and (control.get("closedAt") is not None or replaced_at != _timestamp(control.get("replacedAt")))


def _plan_is_withdrawn(plan, control):
    return control.get("closedAt") is not None or _plan_is_replaced(plan, control)


def _step_ids_with_chat(app, plan_id):
    refs = [chat.get("handoffPlanRef") for chat in app.get("chats") or [] if isinstance(chat, dict)]
    return {str(ref["stepID"]).lower() for ref in refs
            if isinstance(ref, dict) and str(ref.get("planID") or "").lower() == plan_id and ref.get("stepID")}


def _create_lock_path(inbox, chat_id):
    return inbox / f".create-{chat_id}.lock"


def _card_to_replace(options, inbox, card_id):
    path = inbox / f"{card_id}.json"
    card = load(path) if HANDOFF_CARD_ID.fullmatch(card_id) and path.is_file() and not path.is_symlink() else None
    if not isinstance(card, dict):
        raise ValueError(f"Cannot replace '{card_id}': no such open handoff. It was launched or dismissed, or the ID is wrong")
    if card.get("sourceChatID") != options.chat:
        raise ValueError(f"Cannot replace '{card_id}': it belongs to another chat")
    if card.get("replacedAt") is not None:
        raise ValueError(f"Cannot replace '{card_id}': it was already replaced by {card.get('replacedByID')}")
    return {"kind": "card", "id": card_id, "title": card.get("title"), "path": path, "payload": card, "card_ids": [card_id]}


def _plan_to_replace(options, inbox, plan_id, step_card_id=None):
    """The plan must be read under its own lock."""
    label = step_card_id or plan_id
    path = Path(options.handoff_plans) / f"{plan_id}.json"
    plan = load(path) if path.is_file() and not path.is_symlink() else None
    if not isinstance(plan, dict) or plan.get("version") != 1 or not isinstance(plan.get("steps"), list):
        raise ValueError(f"Cannot replace '{label}': no such handoff plan")
    if plan.get("sourceChatID") != options.chat:
        raise ValueError(f"Cannot replace '{label}': it belongs to another chat")
    app = state_value(options.root, "app")
    if not isinstance(app, dict):
        raise ValueError("Switchboard state is unavailable")
    control = _lookup_plan_control(app, plan_id)
    if control.get("cancelledAt") is not None:
        raise ValueError(f"Cannot replace '{label}': the user cancelled this plan")
    if _plan_is_replaced(plan, control):
        raise ValueError(f"Cannot replace '{label}': the plan was already replaced by {plan.get('replacedByID')}")
    if control.get("closedAt") is not None:
        raise ValueError(f"Cannot replace '{label}': the user closed this plan")
    unfinished = _unfinished_step_ids(plan, control)
    if not unfinished:
        raise ValueError(f"Cannot replace '{label}': the plan is already finished")
    launched = _step_ids_with_chat(app, plan_id).union(
        str(key).lower() for field in ("stepLaunchStates", "stepChatIDs") for key in (control.get(field) or {}))
    step_ids = [str(step.get("id") or "").lower() for step in plan["steps"]]
    card_ids = [_deterministic_proposal_id(plan_id, step_id) for step_id in step_ids]
    if step_card_id:
        named = step_ids[card_ids.index(step_card_id)]
        if named in launched or named not in unfinished:
            raise ValueError(f"Cannot replace '{label}': this step was already launched or finished")
    running = [step_ids.index(step_id) + 1 for step_id in unfinished if step_id in launched]
    if running:
        raise ValueError(f"Cannot replace '{label}': step {running[0]} of the plan was launched and is not finished")
    return {"kind": "plan", "id": plan_id, "title": plan.get("title"), "path": path, "payload": plan,
            "card_ids": [card_id for card_id in card_ids if (inbox / f"{card_id}.json").is_file()]}


@contextlib.contextmanager
def _locked_replacement(options, inbox, target):
    """The checked target of `replaces` (None without one). A plan stays locked until its replacement is on disk."""
    if target is None:
        yield None
        return
    plan_id, step_card_id = _normalize_uuid(target), target if HANDOFF_STEP_CARD_ID.fullmatch(target) else None
    if plan_id is None and step_card_id is None:
        yield _card_to_replace(options, inbox, target)
        return
    if not handoff_plans_available(options):
        raise ValueError("Handoff plans are unavailable in this chat")
    plans_dir = Path(options.handoff_plans)
    _ensure_owner_dir(plans_dir, "handoff plans directory")
    if step_card_id:
        for entry in plans_dir.glob("*.json"):
            plan = load(entry) if entry.is_file() and not entry.is_symlink() else None
            steps = plan.get("steps") if isinstance(plan, dict) else None
            if isinstance(steps, list) and any(_deterministic_proposal_id(entry.stem, str(step.get("id"))) == step_card_id for step in steps):
                plan_id = entry.stem
                break
    if plan_id is None or not (plans_dir / f"{plan_id}.json").is_file():
        raise ValueError(f"Cannot replace '{target}': no such handoff plan")
    with _exclusive_file_lock(plans_dir / f"{plan_id}.lock"):
        yield _plan_to_replace(options, inbox, plan_id, step_card_id)


def _write_replacing(inbox, replaced, new_id, card, plan_file=None):
    """Writes the new plan and card, then withdraws the replaced target; a failure leaves only the old target."""
    if replaced:
        card.update(replacesID=replaced["id"], replacesTitle=replaced["title"], replacesKind=replaced["kind"])
    card_path = inbox / f"{card['id']}.json"
    try:
        if plan_file:
            _atomic_write_json(*plan_file)
        _atomic_write_json(card_path, json.dumps(card, ensure_ascii=False).encode("utf-8"))
        if replaced:
            if not replaced["path"].is_file():
                raise ValueError(f"Cannot replace '{replaced['id']}': it was launched or dismissed just now")
            replaced["payload"].update(replacedAt=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), replacedByID=new_id)
            _atomic_write_json(replaced["path"], json.dumps(replaced["payload"], ensure_ascii=False).encode("utf-8"))
    except (OSError, ValueError):
        for path in [card_path] + ([plan_file[0]] if plan_file else []):
            with contextlib.suppress(OSError):
                os.unlink(path)
        raise
    if replaced and replaced["kind"] == "plan":
        # The plan file already says it is replaced, so the app removes a card that stays here.
        for card_id in replaced["card_ids"]:
            with contextlib.suppress(OSError):
                os.unlink(inbox / f"{card_id}.json")


def _replacement_result(inbox, chat_id, replaced):
    cards = []
    for card_id, card in _open_cards(inbox, chat_id):
        item = {"proposal_id": card_id, "title": card.get("title"), "target_project": card.get("targetProjectName"),
                "kind": "plan" if card.get("planID") else "card"}
        if card.get("planID"):
            item.update(plan_id=card["planID"], step_position=card.get("stepPosition"), total_steps=card.get("totalSteps"))
        cards.append(item)
    result = {"open_cards": cards}
    if replaced:
        result["replaced"] = {"id": replaced["id"], "kind": replaced["kind"], "title": replaced["title"], "status": "replaced",
                              "withdrawn_proposal_ids": replaced["card_ids"]}
        if replaced["kind"] == "plan":
            result["replaced"]["plan_id"] = replaced["id"]
    return result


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
            "Provide either steps or steps_json, not both"
        )
    if not has_steps and not has_steps_json:
        raise ValueError(
            "Either steps or steps_json is required"
        )
    if has_steps_json:
        raw_json = arguments.get("steps_json")
        if not isinstance(raw_json, str) or not raw_json.strip():
            actual = _json_type_name(raw_json)
            raise ValueError(
                f"steps_json must be a non-empty JSON array string (got {actual})"
            )
        if len(raw_json.encode("utf-8")) > HANDOFF_PLAN_MAX_FILE_BYTES:
            raise ValueError("Handoff plan exceeds 1 MiB size budget")
        try:
            raw_steps = json.loads(raw_json)
        except json.JSONDecodeError as exc:
            raise ValueError(
                f"steps_json must be valid JSON ({exc.msg})"
            ) from None
        if not isinstance(raw_steps, list):
            actual = _json_type_name(raw_steps)
            raise ValueError(
                f"steps_json must decode to a JSON array of 1..{HANDOFF_PLAN_MAX_STEPS} step objects (got {actual})"
            )
        if not (1 <= len(raw_steps) <= HANDOFF_PLAN_MAX_STEPS):
            raise ValueError(
                f"steps_json must contain 1..{HANDOFF_PLAN_MAX_STEPS} items"
            )
        return raw_steps, True

    raw_steps = arguments.get("steps")
    if not isinstance(raw_steps, list):
        actual = _json_type_name(raw_steps)
        raise ValueError(
            f"steps must be an array of 1..{HANDOFF_PLAN_MAX_STEPS} step objects (got {actual}; pass steps_json as a JSON string when using call_mcp_tool)"
        )
    if not (1 <= len(raw_steps) <= HANDOFF_PLAN_MAX_STEPS):
        raise ValueError(
            f"steps must contain 1..{HANDOFF_PLAN_MAX_STEPS} items"
        )
    return raw_steps, False


def create_handoff_plan(options, arguments):
    if not handoff_plans_available(options):
        raise ValueError("Handoff plans are unavailable in this chat")
    if arguments.keys() - {"title", "steps", "steps_json", "document_path", "shared_context", "skip_verify_build", "delivery_policy", "replaces"}:
        raise ValueError("Unexpected arguments")
    title = _sanitize_single_line(arguments.get("title"), HANDOFF_PLAN_MAX_TITLE_BYTES, "title")
    document_path = _sanitize_document_path(arguments.get("document_path"))
    shared_context = _sanitize_multi_line(arguments.get("shared_context"), HANDOFF_PLAN_MAX_SHARED_CONTEXT_BYTES, "shared_context", required=False)
    plan_skip_verify_build = arguments.get("skip_verify_build", False)
    if not isinstance(plan_skip_verify_build, bool):
        raise ValueError("skip_verify_build must be boolean")
    delivery_policy = arguments.get("delivery_policy")
    if delivery_policy is not None and delivery_policy not in HANDOFF_PLAN_DELIVERY_POLICIES:
        raise ValueError("delivery_policy must be \"plan_branch\" or \"per_step\"")
    replaces = _sanitize_optional_single_line(arguments.get("replaces"), HANDOFF_MAX_ID_BYTES, "replaces")
    raw_steps, used_steps_json = _extract_handoff_plan_steps(arguments)

    app = state_value(options.root, "app")
    if not isinstance(app, dict):
        raise ValueError("Switchboard state is unavailable")
    projects = _registered_projects(options)
    if not projects:
        raise ValueError("No registered Switchboard projects found")

    # The document belongs to the calling chat's project unless only a target project has the file (checked after the steps).
    doc_project_id = None
    doc_project_name = None
    source_project = None
    for chat_entry in (app.get("chats") or []):
        if isinstance(chat_entry, dict) and chat_entry.get("id") == options.chat:
            doc_project_id = chat_entry.get("projectID")
            break
    if doc_project_id:
        for p in projects:
            if p["id"].lower() == str(doc_project_id).lower():
                doc_project_id = p["id"]
                doc_project_name = p["name"]
                source_project = p
                break

    plan_id = str(uuid.uuid4()).lower()
    now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    steps = []
    target_projects = []
    for idx, raw_step in enumerate(raw_steps):
        if not isinstance(raw_step, dict):
            actual = _json_type_name(raw_step)
            if used_steps_json:
                raise ValueError(
                    f"Step {idx + 1} must be an object (got {actual})"
                )
            raise ValueError(
                f"Step {idx + 1} must be an object (got {actual}; if your tool wrapper drops nested objects inside steps, pass steps_json as a JSON string instead)"
            )
        if raw_step.keys() - {"project", "title", "prompt", "worktree", "acceptance_criteria", "model", "effort", "skip_verify_build", "release_checkpoint"}:
            raise ValueError(f"Unexpected fields in step {idx + 1}")
        matched = _resolve_project(raw_step.get("project"), projects)
        target_projects.append(matched)
        step_title = _sanitize_single_line(raw_step.get("title"), HANDOFF_PLAN_MAX_TITLE_BYTES, f"steps[{idx}].title")
        step_prompt = _sanitize_multi_line(raw_step.get("prompt"), HANDOFF_PLAN_MAX_PROMPT_BYTES, f"steps[{idx}].prompt", required=True)
        worktree = raw_step.get("worktree", False)
        if not isinstance(worktree, bool):
            raise ValueError(f"steps[{idx}].worktree must be boolean")
        if "skip_verify_build" in raw_step:
            step_skip_verify_build = raw_step["skip_verify_build"]
            if not isinstance(step_skip_verify_build, bool):
                raise ValueError(f"steps[{idx}].skip_verify_build must be boolean")
        else:
            step_skip_verify_build = plan_skip_verify_build
        release_checkpoint = raw_step.get("release_checkpoint")
        if "release_checkpoint" in raw_step and not isinstance(release_checkpoint, bool):
            raise ValueError(f"steps[{idx}].release_checkpoint must be boolean")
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
        # Absent means the default (the last step only) and keeps the step digest of earlier plans.
        if release_checkpoint is not None:
            step_obj["isReleaseCheckpoint"] = release_checkpoint
        if idx == 0:
            step_obj["proposalID"] = _deterministic_proposal_id(plan_id, step_id)
        steps.append(step_obj)

    doc_project = _document_project(document_path, source_project, target_projects)
    if doc_project is not None:
        doc_project_id, doc_project_name = doc_project["id"], doc_project["name"]

    # One branch needs several steps, all in one project; `HandoffPlan.effectiveDeliveryPolicy` applies the same rule.
    shares_project = len(steps) > 1 and len({step["targetProjectID"].lower() for step in steps}) == 1
    resolved_policy = (delivery_policy or "plan_branch") if shares_project else "per_step"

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
    if resolved_policy == "plan_branch" or delivery_policy is not None:
        plan_payload["deliveryPolicy"] = resolved_policy

    encoded_plan = json.dumps(plan_payload, ensure_ascii=False).encode("utf-8")
    if len(encoded_plan) + len(steps) * HANDOFF_PLAN_STEP_RESERVE_BYTES > HANDOFF_PLAN_MAX_FILE_BYTES:
        raise ValueError("Handoff plan exceeds 1 MiB size budget")

    plans_dir = Path(options.handoff_plans)
    inbox = Path(options.handoff_inbox)
    _ensure_owner_dir(plans_dir, "handoff plans directory")
    _ensure_owner_dir(inbox, "handoff inbox")

    first_proposal = _build_plan_proposal(plan_id, steps[0], 1, len(steps), options.chat, now_iso)
    plan_lock = plans_dir / f"{plan_id}.lock"
    with _exclusive_file_lock(_create_lock_path(inbox, options.chat)), _locked_replacement(options, inbox, replaces) as replaced:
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
            if replaced and existing_id == replaced["id"] or _plan_is_withdrawn(existing_plan, existing_control):
                continue
            if not _plan_is_finished(existing_plan, existing_control):
                active_plans += 1
        if active_plans >= HANDOFF_PLAN_MAX_ACTIVE_PER_CHAT:
            raise ValueError(f"Too many active handoff plans for this chat (max {HANDOFF_PLAN_MAX_ACTIVE_PER_CHAT})")
        _check_pending_limit(inbox, options.chat, replaced)
        with _exclusive_file_lock(plan_lock):
            _write_replacing(inbox, replaced, plan_id, first_proposal, (plans_dir / f"{plan_id}.json", encoded_plan))

    selections = _resolve_step_selections(options, steps, app)
    missing_video_guide = _looks_like_ui_feature_plan(title, steps) and not _has_video_guide_step(steps)
    result = {
        "created": True,
        "plan_id": plan_id,
        "title": title,
        "step_count": len(steps),
        "delivery_policy": resolved_policy,
        "first_step_id": steps[0]["id"],
        "proposal_id": first_proposal["id"],
        **selections[0],
        "steps": [{"step_id": step["id"], "title": step["title"], **selection} for step, selection in zip(steps, selections)],
        **_replacement_result(inbox, options.chat, replaced),
        "status": "awaiting_user_confirmation",
        "message": "Handoff plan created and Step 1 card staged. Nothing has been launched yet; " + (
            "if the user asked to do this work, call launch_plan now with this plan_id; if the user asked only to prepare it, leave the plan."
            if getattr(options, "coordinator", False) else "wait for the user to confirm."),
    }
    if missing_video_guide:
        result["missing_video_guide_step"] = True
        result["video_guide_warning"] = (
            "This multi-step plan appears to ship a user-facing UI feature but has no final feature-video-guide step. "
            "Add a final video guide step (pass replaces=plan_id) unless this is a non-UI or minor change."
        )
    return result


HANDOFF_PLAN_STEP_RESULTS = ("done", "not_done")
HANDOFF_PLAN_DELIVERY_POLICIES = ("plan_branch", "per_step")
VIDEO_GUIDE_MARKERS = (
    "feature-video-guide", "video guide", "video-guide", "demo video", "screencast",
    "walkthrough video", "feature video", "видеогайд", "видео-гайд", "видеообзор", "демо-видео", "демо видео",
)
UI_FEATURE_SIGNALS = (
    "screen", "panel", "drawer", "modal", "sheet", "popover", "sidebar", "toolbar",
    "dashboard", "lightbox", "preview", "overlay", "onboarding", "settings ui",
    "settings view", "settings page", "ui ", " ui", "ux ", " ux", "view", "page",
    "tab", "card", "widget", "gallery", "player", "viewer",
    "экран", "панел", "шторк", "модалк", "сайдер", "сайдбар", "тулбар", "дашборд",
    "превью", "просмотр", "интерфейс", "вкладк", "карточк", "виджет", "галере", "настройк",
)
NON_FEATURE_TITLE_SIGNALS = (
    "fix ", "bugfix", "hotfix", "refactor", "cleanup", "clean up", "lint", "chore",
    "ci ", "test ", "tests", "migration", "backend", "permission", "sandbox", "script",
    "исправлен", "почин", "багфикс", "рефактор", "очистк", "тест", "доступ", "песочниц", "скрипт", "бэкенд",
)


def _has_video_guide_step(steps):
    for step in steps or ():
        combined = f"{step.get('title') or ''}\n{step.get('prompt') or ''}".lower()
        if any(marker in combined for marker in VIDEO_GUIDE_MARKERS):
            return True
    return False


def _looks_like_ui_feature_plan(title, steps):
    if len(steps or ()) < 2:
        return False
    title_lower = (title or "").lower()
    non_feature = any(sig in title_lower for sig in NON_FEATURE_TITLE_SIGNALS)
    title_has_ui = any(sig in title_lower for sig in UI_FEATURE_SIGNALS)
    if non_feature and not title_has_ui:
        return False
    combined = " ".join([title or "", *(str(step.get("title") or "") for step in steps)]).lower()
    return any(sig in combined for sig in UI_FEATURE_SIGNALS)


def _changed_files(app, chat, commit_sha):
    """Files of the commit in the chat's working directory, within the caps; empty on any git failure."""
    worktree = chat.get("worktree") or {}
    project = next((p for p in app.get("projects") or [] if isinstance(p, dict) and p.get("id") == chat.get("projectID")), {})
    folder = os.path.join(worktree["path"], worktree.get("subfolder") or "") if worktree.get("path") else project.get("path")
    if not folder:
        return []
    try:
        output = subprocess.run(
            ["/usr/bin/git", "-C", folder, "diff-tree", "--no-commit-id", "--name-only", "-r", "-z", commit_sha, "--"],
            stdin=subprocess.DEVNULL, capture_output=True, timeout=5, check=True,
            env={**os.environ, "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1"},
        ).stdout.decode("utf-8", "replace")
    except (OSError, ValueError, subprocess.SubprocessError):
        return []
    files, size = [], 0
    for name in output.split("\0"):
        if not name or not name.isprintable():
            continue
        size += len(name.encode("utf-8"))
        if len(files) == HANDOFF_PLAN_MAX_CHANGED_FILES or size > HANDOFF_PLAN_MAX_CHANGED_FILES_BYTES:
            break
        files.append(name)
    return files


def complete_handoff_step(options, arguments):
    if not handoff_plans_available(options):
        raise ValueError("Handoff plans are unavailable in this chat")
    if arguments.keys() - {"summary", "result", "commit_sha", "next_step_notes", "plan_id"}:
        raise ValueError("Unexpected arguments")
    summary = _sanitize_multi_line(arguments.get("summary"), HANDOFF_PLAN_MAX_SUMMARY_BYTES, "summary", required=True)
    result = arguments.get("result", "done")
    if result not in HANDOFF_PLAN_STEP_RESULTS:
        raise ValueError("result must be \"done\" or \"not_done\"")
    commit_sha = _sanitize_commit_sha(arguments.get("commit_sha"))
    next_step_notes = _sanitize_multi_line(arguments.get("next_step_notes"), HANDOFF_PLAN_MAX_NOTES_BYTES, "next_step_notes", required=False)
    requested_plan_id = None
    if arguments.get("plan_id") is not None:
        requested_plan_id = _normalize_uuid(arguments.get("plan_id"))
        if not requested_plan_id:
            raise ValueError("Invalid plan_id")

    app = state_value(options.root, "app")
    if not isinstance(app, dict):
        raise ValueError("Switchboard state is unavailable")
    calling_chat = None
    for chat_entry in (app.get("chats") or []):
        if isinstance(chat_entry, dict) and chat_entry.get("id") == options.chat:
            calling_chat = chat_entry
            break
    if not isinstance(calling_chat, dict) or not isinstance(calling_chat.get("handoffPlanRef"), dict):
        raise ValueError("This chat is not assigned to a handoff plan step")
    ref = calling_chat["handoffPlanRef"]
    plan_id = _normalize_uuid(ref.get("planID"))
    step_id = _normalize_uuid(ref.get("stepID"))
    if not plan_id or not step_id:
        raise ValueError("Invalid handoffPlanRef on chat")
    if requested_plan_id is not None and requested_plan_id != plan_id:
        raise ValueError("plan_id does not match this chat's assigned handoff plan")

    control = _lookup_plan_control(app, plan_id)
    if control.get("cancelledAt") is not None:
        raise ValueError("This handoff plan was cancelled")

    plans_dir = Path(options.handoff_plans)
    inbox = Path(options.handoff_inbox)
    _ensure_owner_dir(plans_dir, "handoff plans directory")
    _ensure_owner_dir(inbox, "handoff inbox")
    # Before the lock: git may take seconds, and the app waits for the same lock.
    changed_files = _changed_files(app, calling_chat, commit_sha) if commit_sha is not None else []

    plan_path = plans_dir / f"{plan_id}.json"
    lock_path = plans_dir / f"{plan_id}.lock"
    with _exclusive_file_lock(lock_path):
        if plan_path.is_symlink() or not plan_path.is_file():
            raise ValueError("Handoff plan file not found")
        if plan_path.stat().st_size > HANDOFF_PLAN_MAX_FILE_BYTES:
            raise ValueError("Handoff plan file exceeds size limit")
        plan = load(plan_path)
        if not isinstance(plan, dict) or plan.get("version") != 1 or not isinstance(plan.get("steps"), list):
            raise ValueError("Handoff plan file is corrupted")
        steps = plan["steps"]
        current_index = next((i for i, s in enumerate(steps) if isinstance(s, dict) and str(s.get("id") or "").lower() == step_id), None)
        if current_index is None:
            raise ValueError("Step not found in handoff plan")
        current_step = steps[current_index]

        manual_done = {k.lower() for k in (control.get("manualStepCompletions") or {}).keys() if isinstance(k, str)}
        skipped_ids = {k.lower() for k in (control.get("skippedStepIDs") or []) if isinstance(k, str)}
        dismissed_ids = {k.lower() for k in (control.get("dismissedStepIDs") or []) if isinstance(k, str)}
        launch_states = {str(k).lower(): str(v) for k, v in (control.get("stepLaunchStates") or {}).items()}
        launched_step_ids = _step_ids_with_chat(app, plan_id)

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
        should_stage_card = bool(next_step is not None and not next_already_launched and not next_dismissed
                                 and not _plan_is_withdrawn(plan, control))
        now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        if current_step.get("status") == "completed":
            # Idempotent repeat call: recover missing card after a crash, but never resurrect a dismissed or launched step.
            card_staged = False
            if should_stage_card:
                card_path = inbox / f"{det_id}.json"
                if not card_path.is_file():
                    _check_pending_limit(inbox, options.chat, exclude_id=det_id)
                    proposal = _build_plan_proposal(plan_id, next_step, next_index + 1, len(steps), options.chat, now_iso)
                    _atomic_write_json(card_path, json.dumps(proposal, ensure_ascii=False).encode("utf-8"))
                card_staged = True
            return {
                "completed": True,
                "already_completed": True,
                "result": current_step.get("result", "done"),
                "changed_files": current_step.get("changedFiles") or [],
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
            _check_pending_limit(inbox, options.chat, exclude_id=det_id)

        current_step["status"] = "completed"
        current_step["result"] = result
        current_step["summary"] = summary
        if commit_sha is not None:
            current_step["commitSHA"] = commit_sha
        if changed_files:
            current_step["changedFiles"] = changed_files
        if next_step_notes is not None:
            current_step["nextStepNotes"] = next_step_notes
        current_step["completedAt"] = now_iso
        current_step["completedByChatID"] = options.chat

        if next_step is not None and not next_already_launched:
            next_step["status"] = "staged"
            next_step["proposalID"] = det_id
        plan["updatedAt"] = now_iso

        encoded_plan = json.dumps(plan, ensure_ascii=False).encode("utf-8")
        if len(encoded_plan) > HANDOFF_PLAN_MAX_FILE_BYTES and changed_files:
            # The per-step reserve does not count the file list, so a full plan completes without it.
            del current_step["changedFiles"]
            changed_files = []
            encoded_plan = json.dumps(plan, ensure_ascii=False).encode("utf-8")
        if len(encoded_plan) > HANDOFF_PLAN_MAX_FILE_BYTES:
            raise ValueError("Updated handoff plan exceeds 1 MiB size limit")
        _atomic_write_json(plan_path, encoded_plan)

        if should_stage_card:
            proposal = _build_plan_proposal(plan_id, next_step, next_index + 1, len(steps), options.chat, now_iso)
            _atomic_write_json(inbox / f"{det_id}.json", json.dumps(proposal, ensure_ascii=False).encode("utf-8"))

    response = {
        "completed": True,
        "already_completed": False,
        "result": result,
        "changed_files": changed_files,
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
    if next_step is None:
        response["plan_summary_hint"] = (
            "Plan finished. Include a clear user-facing final summary in your reply: what shipped, key user scenarios, and how to start using it."
        )
        if _looks_like_ui_feature_plan(plan.get("title", ""), steps) and not _has_video_guide_step(steps):
            response["missing_video_guide_step"] = True
    return response
