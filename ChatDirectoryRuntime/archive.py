"""App-owned chat archive tools of the Overview coordinator (`archive_chat`, `unarchive_chat`).

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
It writes one request file and waits for the app's answer; the app makes every check and the change itself.
"""
import sys

sys.dont_write_bytecode = True

import contextlib
import json
import os
import re
import time
import uuid
from pathlib import Path

CHAT_ID = re.compile(r"(?:web:)?[A-Za-z0-9-]{1,100}")
REFERENCE = "switchboard-chat:"


def exchange(folder, payload, timeout, poll_interval=0.1):
    """Writes one request for the app and returns its answer. A request the app has taken is never written again."""
    inbox = Path(folder)
    if inbox.is_symlink():
        raise ValueError("Invalid request folder")
    os.makedirs(inbox, mode=0o700, exist_ok=True)
    request_id = str(uuid.uuid4())
    request, reply = inbox / f"{request_id}.request.json", inbox / f"{request_id}.response.json"
    payload = {"version": 1, "id": request_id, **payload, "expiresAt": time.time() + timeout}
    temporary = inbox / f".{request_id}.tmp"
    try:
        with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as stream:
            json.dump(payload, stream, ensure_ascii=False)
        os.replace(temporary, request)
    except OSError:
        with contextlib.suppress(OSError):
            os.unlink(temporary)
        raise
    deadline = time.monotonic() + timeout
    while not reply.exists():
        if time.monotonic() >= deadline:
            try:
                os.unlink(request)
            except FileNotFoundError:
                raise RuntimeError("Switchboard took the request but did not answer. The result is unknown: check the chat, do not repeat the call.") from None
            raise RuntimeError("Switchboard did not take the request. Nothing was changed.")
        time.sleep(poll_interval)
    answer = json.loads(reply.read_text(encoding="utf-8"))
    with contextlib.suppress(OSError):
        os.unlink(reply)
    return answer


def set_archived(options, arguments, archived, timeout=40.0, poll_interval=0.1):
    allowed = {"chat_id", "allow_unfinished_plan_step"} if archived else {"chat_id"}
    if arguments.keys() - allowed:
        raise ValueError("Unexpected arguments")
    chat = arguments.get("chat_id")
    chat = chat.strip().removeprefix(REFERENCE) if isinstance(chat, str) else ""
    if not CHAT_ID.fullmatch(chat):
        raise ValueError("chat_id must be one chat ID, not a title")
    allow_plan = arguments.get("allow_unfinished_plan_step", False)
    if not isinstance(allow_plan, bool):
        raise ValueError("allow_unfinished_plan_step must be a boolean")
    answer = exchange(options.chat_archive, {"sourceChatID": options.chat, "chatID": chat, "archived": archived,
                                             "allowUnfinishedPlanStep": allow_plan}, timeout, poll_interval)
    subject = {key: answer[key] for key in ("title", "project") if answer.get(key)}
    if answer.get("status") not in ("done", "unchanged"):
        name = f"\"{subject['title']}\": " if "title" in subject else ""
        raise ValueError(name + str(answer.get("message") or answer.get("status")))
    return {"status": answer["status"], "chat_id": chat, **subject, "message": answer.get("message", "")}
