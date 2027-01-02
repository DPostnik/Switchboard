"""Typed settings proposals (`propose_settings_change`).

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
It checks the arguments and writes one `SettingsProposal` JSON file into the chat's own folder. The app checks the values
against the current settings and shows the request; only the user applies it.
"""
import sys

sys.dont_write_bytecode = True

import contextlib
import json
import os
import re
import uuid

# `SettingsProposalReview` and `SettingsProposalInbox` in the app.
REASON_LIMIT = 300
TEXT_LIMIT = 1000
LIST_LIMIT = 64
# The app drops further entries of these lists without a line (`KeychainItemRule`, `SSHTargetRule`).
SHORT_LISTS = {"add_keychain_items": 8, "add_ssh_targets": 8}
SIZE_LIMIT = 64 * 1024
# An empty list clears the stored one; in every other field it changes nothing.
CLEARING_LISTS = {"autonomy_hotspots", "autonomy_protected_paths"}
# `false` in these changes nothing.
SWITCHES = {"clear_coding_worker", "remove_backlog_hub"}
ACRONYMS = {"ssh": "SSH", "mcp": "MCP"}
# Removal goes by user and host; the app's format also needs a valid key name, which agents never see.
REMOVED_KEY_NAME = "id_ed25519"
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]")

_TEXT, _FLAG, _NUMBER = {"type": "string"}, {"type": "boolean"}, {"type": "integer"}
_TEXTS = {"type": "array", "items": _TEXT}


def _object(properties, required=()):
    return {"type": "object", "properties": properties, **({"required": list(required)} if required else {}), "additionalProperties": False}


def _list(item):
    return {"type": "array", "items": item}


_FOLDERS = _list(_object({"path": _TEXT, "writable": _FLAG}, ("path", "writable")))
_KEYCHAIN = _list(_object({"service": _TEXT, "account": _TEXT}, ("service",)))
_SSH = {"host": _TEXT, "user": _TEXT, "port": _NUMBER}
_MODEL = _object({"model": _TEXT, "effort": _TEXT})
_WORKER = {"enabled": _FLAG, "model": _TEXT, "effort": _TEXT}

_CHANGE = _object({
    "project": {"type": "string", "description": "UUID, path or name"},
    "sandbox": _FLAG,
    "add_presets": _TEXTS, "remove_presets": _TEXTS,
    "add_folders": _FOLDERS, "remove_folders": _TEXTS,
    "add_commands": _TEXTS, "remove_commands": _TEXTS,
    "add_keychain_items": _KEYCHAIN, "remove_keychain_items": _KEYCHAIN,
    "add_ssh_targets": _list(_object({**_SSH, "key_name": {"type": "string", "description": "File name in ~/.ssh"}}, ("host", "user", "key_name"))),
    "remove_ssh_targets": _list(_object(_SSH, ("host", "user"))),
    "memory_scope": {"type": "string", "description": "isolated, personal, shared:<name> or off"},
    "chat_role": _TEXT, "job_role": _TEXT,
    "add_add_ons": _TEXTS, "remove_add_ons": _TEXTS,
    "development_env_files": _FLAG,
    "add_allowed_domains": _TEXTS, "remove_allowed_domains": _TEXTS,
    "add_cookie_sites": _TEXTS, "remove_cookie_sites": _TEXTS,
    "approve_mcp_servers": _TEXTS, "revoke_mcp_servers": _TEXTS,
    "chat_models": {**_object({"codex": _MODEL, "claude-code": _MODEL, "antigravity": _MODEL}), "description": "{} for an agent restores the app default"},
    "coding_worker": _object(_WORKER), "clear_coding_worker": _FLAG,
    "autonomy_mode": {"type": "string", "enum": ["off", "groomingOnly", "branchOnly", "fullCycle"]},
    "autonomy_verify_command": _TEXT, "autonomy_prepare_command": _TEXT,
    "autonomy_hotspots": _TEXTS, "autonomy_protected_paths": _TEXTS,
}, ("project",))

TOOL = {
    "name": "propose_settings_change",
    "description": "Ask the user to change Switchboard settings, app-wide or per project. Nothing changes until the user applies the request. "
                   "Read `get_project_settings` first; send only the fields to change, once. No secrets.",
    "inputSchema": _object({
        "reason": {"type": "string", "maxLength": REASON_LIMIT, "description": "Shown to the user"},
        "changes": {"type": "array", "minItems": 1, "maxItems": 32, "items": _CHANGE},
        "semantic_memory": _FLAG,
        "turn_progress_auto_summary": _FLAG,
        "coding_worker": _object({**_WORKER, "max_turns": _NUMBER, "timeout_seconds": _NUMBER}),
        "visual_task_routing": _object({"enabled": _FLAG, "model": _TEXT}),
        "autonomy_enabled": _FLAG,
        "autonomy_self_healing": {"type": "string", "enum": ["off", "shadow", "live"]},
        "add_shared_roots": _FOLDERS, "remove_shared_roots": _TEXTS,
        "backlog_hub": _object({"hub_path": _TEXT, "backlog_file": _TEXT, "inbox_folder": _TEXT}, ("hub_path",)),
        "remove_backlog_hub": _FLAG,
    }),
    "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False},
}
_TYPES = {"string": str, "boolean": bool, "integer": int, "array": list, "object": dict}


def _check(value, schema, path):
    """Checks `value` against the subset of JSON Schema that `TOOL` uses, so that the two cannot differ."""
    kind = schema["type"]
    if type(value) is not _TYPES[kind]:
        raise ValueError(f"{path} must be of type {kind}")
    name = path.rsplit(".", 1)[-1]
    if kind == "string":
        limit = schema.get("maxLength", TEXT_LIMIT)
        if len(value) > limit:
            raise ValueError(f"{path} must have at most {limit} characters")
        if name != "reason" and CONTROL.search(value):
            raise ValueError(f"{path} must be one line without control characters")
        if value not in schema.get("enum", (value,)):
            raise ValueError(f"{path} must be one of: {', '.join(schema['enum'])}")
    elif kind == "array":
        limit = schema.get("maxItems", SHORT_LISTS.get(name, LIST_LIMIT))
        if not schema.get("minItems", 0) <= len(value) <= limit:
            raise ValueError(f"{path} must have {schema.get('minItems', 0)} to {limit} entries")
        for index, item in enumerate(value):
            _check(item, schema["items"], f"{path}[{index}]")
    elif kind == "object":
        # The unknown name is not repeated: it may hold text of a secret.
        if value.keys() - schema["properties"].keys():
            raise ValueError(f"Unexpected fields in {path}. Allowed: {', '.join(schema['properties'])}")
        for key in schema.get("required", ()):
            if key not in value:
                raise ValueError(f"{path}.{key} is required")
        for key, item in value.items():
            _check(item, schema["properties"][key], f"{path}.{key}")


def _asks(key, value):
    """Whether a field can change anything."""
    if value in ([], {}):
        return key in CLEARING_LISTS
    return not (key in SWITCHES and value is False)


def _camel(key):
    first, *rest = key.split("_")
    return first + "".join(ACRONYMS.get(part, part.capitalize()) for part in rest)


def _mapped(value):
    if isinstance(value, dict):
        return {_camel(key): _mapped(item) for key, item in value.items()}
    return [_mapped(item) for item in value] if isinstance(value, list) else value


def _write(folder, name, data):
    """A new owner-only file that appears complete. The folder is opened without following a link and then used by descriptor."""
    try:
        os.makedirs(folder, mode=0o700, exist_ok=True)
        directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        raise ValueError("The settings proposal folder is not available. Nothing was proposed.") from None
    temporary = f".{name}.tmp"
    try:
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
        try:
            with os.fdopen(descriptor, "wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(temporary, name, src_dir_fd=directory, dst_dir_fd=directory)
        except OSError:
            with contextlib.suppress(OSError):
                os.unlink(temporary, dir_fd=directory)
            raise
    finally:
        os.close(directory)


def propose_settings_change(folder, arguments):
    _check(arguments, TOOL["inputSchema"], "arguments")
    asked = {key: value for key, value in arguments.items() if key not in ("reason", "changes") and _asks(key, value)}
    changes, summary = [], [f"app: {', '.join(asked)}"] if asked else []
    for index, change in enumerate(arguments.get("changes", [])):
        project = change["project"].strip()
        fields = {key: value for key, value in change.items() if key != "project" and _asks(key, value)}
        if not project or not fields:
            raise ValueError(f"arguments.changes[{index}] needs a project and at least one change")
        if "remove_ssh_targets" in fields:
            fields["remove_ssh_targets"] = [{**target, "key_name": REMOVED_KEY_NAME} for target in fields["remove_ssh_targets"]]
        changes.append({"project": project, **fields})
        summary.append(f"{project}: {', '.join(fields)}")
    if not summary:
        raise ValueError("The request changes nothing. Name at least one setting.")
    payload = {**asked, **({"changes": changes} if changes else {})}
    reason = arguments.get("reason", "").strip()
    if reason:
        payload["reason"] = reason
    data = json.dumps(_mapped(payload), ensure_ascii=False).encode("utf-8", "replace")
    if len(data) > SIZE_LIMIT:
        raise ValueError("The request is larger than 64 KiB. Split it.")
    proposal = f"prop-{uuid.uuid4().hex[:12]}"
    _write(folder, f"{proposal}.json", data)
    return {"status": "proposed", "proposal_id": proposal, "summary": "; ".join(summary),
            "message": "Nothing has changed yet: the request waits for the user's decision in Switchboard. Tell the user, do not send it again, "
                       "and continue independent work. Switchboard messages this chat after the decision."}
