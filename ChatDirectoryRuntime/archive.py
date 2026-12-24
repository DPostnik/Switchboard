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


def set_archived(options, arguments, archived, timeout=40.0, poll_interval=0.1):
    allowed = {"chat_id", "allow_unfinished_plan_step"} if archived else {"chat_id"}
    if arguments.keys() - allowed:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    chat = arguments.get("chat_id")
    chat = chat.strip().removeprefix(REFERENCE) if isinstance(chat, str) else ""
    if not CHAT_ID.fullmatch(chat):
        raise ValueError("chat_id must be one chat ID, not a title / chat_id - это ID одного чата, а не название")
    allow_plan = arguments.get("allow_unfinished_plan_step", False)
    if not isinstance(allow_plan, bool):
        raise ValueError("allow_unfinished_plan_step must be a boolean / allow_unfinished_plan_step должен быть boolean")
    inbox = Path(options.chat_archive)
    if inbox.is_symlink():
        raise ValueError("Invalid archive inbox / Недопустимая папка запросов")
    os.makedirs(inbox, mode=0o700, exist_ok=True)
    request_id = str(uuid.uuid4())
    request, reply = inbox / f"{request_id}.request.json", inbox / f"{request_id}.response.json"
    payload = {"version": 1, "id": request_id, "sourceChatID": options.chat, "chatID": chat, "archived": archived,
               "allowUnfinishedPlanStep": allow_plan, "expiresAt": time.time() + timeout}
    temporary = inbox / f".{request_id}.tmp"
    try:
        with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as stream:
            json.dump(payload, stream)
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
                raise RuntimeError("Switchboard took the request but did not answer. The result is unknown: check the chat, do not repeat the call. / "
                                   "Switchboard принял запрос, но не ответил. Результат неизвестен: проверь чат, не повторяй вызов.") from None
            raise RuntimeError("Switchboard did not take the request. Nothing was changed. / Switchboard не принял запрос. Ничего не изменено.")
        time.sleep(poll_interval)
    answer = json.loads(reply.read_text(encoding="utf-8"))
    with contextlib.suppress(OSError):
        os.unlink(reply)
    subject = {key: answer[key] for key in ("title", "project") if answer.get(key)}
    if answer.get("status") not in ("done", "unchanged"):
        name = f"\"{subject['title']}\": " if "title" in subject else ""
        raise ValueError(name + str(answer.get("message") or answer.get("status")))
    return {"status": answer["status"], "chat_id": chat, **subject, "message": answer.get("message", "")}
