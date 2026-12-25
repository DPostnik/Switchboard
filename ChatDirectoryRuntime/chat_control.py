"""App-owned chat-control tools of the Overview coordinator.

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
It checks the arguments, writes one request file with the coordinator's token and waits for the app's answer; the app
decides whether the coordinator may act now and does the work. A call is never repeated here.
"""
import sys

sys.dont_write_bytecode = True

import os
import re
import time

CHAT_ID = re.compile(r"(?:web:)?[A-Za-z0-9-]{1,100}")
REQUEST_ID = re.compile(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")
DECISIONS = ("allow_once", "deny")
TOKEN = re.compile(r"[0-9a-f]{64}")
REFERENCE = "switchboard-chat:"
MAX_TEXT_BYTES = 16_000
MAX_REASON_BYTES = 500
MAX_MODEL_BYTES = 128
MAX_EFFORT_BYTES = 32

# Argument name -> whether the tool requires it.
ARGUMENTS = {
    "send_chat_message": {"chat_id": True, "text": True, "interrupt_if_busy": False, "reason": True},
    "stop_chat": {"chat_id": True, "reason": True},
    "continue_chat": {"chat_id": True, "text": False, "reason": True},
    "set_chat_model": {"chat_id": True, "model": False, "effort": False, "reason": True},
    "list_pending_access_requests": {"chat_id": False},
    "decide_access_request": {"chat_id": True, "request_id": True, "decision": True, "reason": True},
}
REQUEST_KEYS = {"chat_id": "chatID", "interrupt_if_busy": "interruptIfBusy", "request_id": "requestID"}
LIMITS = {"text": MAX_TEXT_BYTES, "reason": MAX_REASON_BYTES, "model": MAX_MODEL_BYTES, "effort": MAX_EFFORT_BYTES}


def _value(key, value):
    if key == "interrupt_if_busy":
        if not isinstance(value, bool):
            raise ValueError("interrupt_if_busy must be a boolean")
        return value
    if not isinstance(value, str):
        raise ValueError(f"{key} must be a string")
    if key == "chat_id":
        chat = value.strip().removeprefix(REFERENCE)
        if not CHAT_ID.fullmatch(chat):
            raise ValueError("chat_id must be one chat ID, not a title")
        return chat
    if key == "request_id":
        if not REQUEST_ID.fullmatch(value.strip()):
            raise ValueError("request_id must be the ID from list_pending_access_requests")
        return value.strip()
    if key == "decision":
        if value not in DECISIONS:
            raise ValueError("decision must be allow_once or deny")
        return value
    try:
        size = len(value.encode("utf-8"))
    except UnicodeEncodeError:
        raise ValueError(f"{key} is not valid text") from None
    if not value.strip() or size > LIMITS[key]:
        raise ValueError(f"{key} must have 1 to {LIMITS[key]} UTF-8 bytes")
    return value if key == "text" else value.strip()


def validated(name, arguments):
    allowed = ARGUMENTS[name]
    if arguments.keys() - allowed.keys():
        raise ValueError("Unexpected arguments")
    missing = [key for key, required in allowed.items() if required and key not in arguments]
    if missing:
        raise ValueError("Missing arguments: " + ", ".join(missing))
    if name == "set_chat_model" and not {"model", "effort"} & arguments.keys():
        raise ValueError("Pass model, effort or both")
    return {key: _value(key, value) for key, value in arguments.items()}


def read_token(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, encoding="ascii", errors="replace") as stream:
        token = stream.read(65)
    if not TOKEN.fullmatch(token):
        raise ValueError("Chat control is not available")
    return token


def call(options, name, arguments, exchange, timeout=45.0, poll_interval=0.1):
    """`exchange` is the mailbox of `archive.py`: one request file, one answer, no second attempt."""
    values = validated(name, arguments)
    payload = {"token": read_token(options.chat_control_token_file), "sourceChatID": options.chat, "action": name, "createdAt": time.time(),
               **{REQUEST_KEYS.get(key, key): value for key, value in values.items()}}
    answer = exchange(options.chat_control, payload, timeout, poll_interval)
    subject = {key: answer[key] for key in ("title", "project") if answer.get(key)}
    status, message = answer.get("status"), str(answer.get("message") or answer.get("status"))
    if status not in ("done", "queued", "unchanged"):
        name = f"\"{subject['title']}\": " if "title" in subject else ""
        raise ValueError(name + message)
    if "requests" in answer:
        return {"untrusted_data": True, "requests": answer["requests"], "message": message}
    return {"status": status, "chat_id": values.get("chat_id"), **subject, "message": message}
