"""App-owned release pool (`park_branch`).

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
It checks the arguments, writes one request file and waits for the app's answer; the app finds the branch, checks it and pins its commit.
"""
import sys

sys.dont_write_bytecode = True

# `BatchPoolEntry.maximumTitleLength` and `maximumVerifyHintLength` in the app, which shortens the texts again.
TITLE_LIMIT = 200
HINT_LIMIT = 500

TOOL = {
    "name": "park_branch",
    "description": "Hand the finished, committed work of this chat's worktree to the release pool. The app pins the current HEAD itself. "
                   "Needs a clean linked worktree without CHANGELOG.md edits, .env files, docs/, symlinks or submodules. "
                   "This builds and publishes nothing. A new call replaces this chat's waiting entry.",
    "inputSchema": {"type": "object", "properties": {
        "title": {"type": "string", "maxLength": TITLE_LIMIT, "description": "One line: what the work changes"},
        "needs_manual_live": {"type": "boolean", "description": "The user should look at it live; the release does not wait, the user gets a notice with verify_hint. The app also sets this by the changed files"},
        "verify_hint": {"type": "string", "maxLength": HINT_LIMIT, "description": "What the user should check; shown as text only"},
    }, "required": ["title"], "additionalProperties": False},
    "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True},
}


def _text(arguments, name, limit):
    value = arguments[name]
    if not isinstance(value, str) or not value.strip() or len(value) > limit:
        raise ValueError(f"{name} must be a non-empty string of at most {limit} characters")
    return value


def call(options, arguments, exchange, timeout=30.0, poll_interval=0.05):
    if arguments.keys() - TOOL["inputSchema"]["properties"].keys():
        raise ValueError("Unexpected arguments")
    if "title" not in arguments:
        raise ValueError("title is required")
    payload = {"sourceChatID": options.chat, "title": _text(arguments, "title", TITLE_LIMIT)}
    if "needs_manual_live" in arguments:
        if not isinstance(arguments["needs_manual_live"], bool):
            raise ValueError("needs_manual_live must be a boolean")
        payload["needsManualLive"] = arguments["needs_manual_live"]
    if "verify_hint" in arguments:
        payload["verifyHint"] = _text(arguments, "verify_hint", HINT_LIMIT)
    answer = exchange(options.batch_pool, payload, timeout, poll_interval)
    if answer.get("status") not in ("parked", "unchanged"):
        raise ValueError(str(answer.get("message") or answer.get("status")))
    return {"status": answer["status"], "entry_id": answer["entryID"], "pool_status": answer["poolStatus"],
            "pinned_head_sha": answer["pinnedHeadSHA"], "base_sha": answer["baseSHA"],
            "needs_manual_live": answer["needsManualLive"], "superseded": answer["superseded"], "message": answer.get("message", "")}
