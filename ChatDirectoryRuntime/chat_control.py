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
PRIORITIES = ("normal", "back_of_queue")
TOKEN = re.compile(r"[0-9a-f]{64}")
REFERENCE = "switchboard-chat:"
MAX_TEXT_BYTES = 16_000
MAX_REASON_BYTES = 500
MAX_MODEL_BYTES = 128
MAX_EFFORT_BYTES = 32
MAX_TITLE_BYTES = 240
MAX_PROMPT_BYTES = 16_384
MAX_CRITERIA_BYTES = 4096
MAX_SUMMARY_BYTES = 4096
MAX_PROJECT_BYTES = 1024

# Argument name -> whether the tool requires it. An absent `auto_advance` stays absent: the app chooses the default.
# `reopen_dismissed_step_id` is accepted from older prompts; the app brings back closed cards without it.
ARGUMENTS = {
    "send_chat_message": {"chat_id": True, "text": True, "interrupt_if_busy": False, "reason": True},
    "stop_chat": {"chat_id": True, "reason": True},
    "continue_chat": {"chat_id": True, "text": False, "reason": True},
    "set_chat_model": {"chat_id": True, "model": False, "effort": False, "reason": True},
    "list_pending_access_requests": {"chat_id": False},
    "decide_access_request": {"chat_id": True, "request_id": True, "decision": True, "reason": True},
    "launch_handoff": {"proposal_id": True, "model": False, "effort": False, "reason": True},
    "launch_plan": {"plan_id": True, "auto_advance": False, "reopen_dismissed_step_id": False, "reason": True},
    "pause_plan": {"plan_id": True, "stop_active_step": False, "reason": True},
    "resume_plan": {"plan_id": True, "continue_active_step": False, "reason": True},
    "set_plan_auto_advance": {"plan_id": True, "enabled": True, "reason": True},
    "append_plan_step": {"plan_id": True, "project": True, "title": True, "prompt": True, "worktree": False,
                         "acceptance_criteria": False, "model": False, "effort": False, "reason": True},
    "update_plan_step": {"plan_id": True, "step_id": True, "project": False, "title": False, "prompt": False, "worktree": False,
                         "acceptance_criteria": False, "model": False, "effort": False, "skipped": False, "reason": True},
    "advance_plan_step": {"plan_id": True, "summary": False, "reopen_dismissed_step_id": False, "reason": True},
    "queue_plan": {"plan_id": True, "after_plan_id": False, "after_chat_id": False, "priority": False, "auto_advance": False,
                   "reopen_dismissed_step_id": False, "reason": True},
    "dequeue_plan": {"plan_id": True, "reason": True},
}
REQUEST_KEYS = {"chat_id": "chatID", "interrupt_if_busy": "interruptIfBusy", "request_id": "requestID", "proposal_id": "proposalID",
                "plan_id": "planID", "after_plan_id": "afterPlanID", "after_chat_id": "afterChatID", "step_id": "stepID", "acceptance_criteria": "acceptanceCriteria", "auto_advance": "autoAdvance",
                "stop_active_step": "stopActiveStep", "continue_active_step": "continueActiveStep",
                "reopen_dismissed_step_id": "reopenDismissedStepID"}
BOOLEANS = {"interrupt_if_busy", "auto_advance", "stop_active_step", "continue_active_step", "enabled", "worktree", "skipped"}
IDENTIFIERS = {"proposal_id", "plan_id", "after_plan_id", "step_id", "reopen_dismissed_step_id"}
MULTILINE = {"text", "prompt", "acceptance_criteria", "summary"}
# An empty string means "the default" in a new step and "clear" in a changed one.
CLEARABLE = {"launch_handoff": {"model", "effort"}, "append_plan_step": {"acceptance_criteria", "model", "effort"},
             "update_plan_step": {"acceptance_criteria", "model", "effort"}, "advance_plan_step": {"summary"}}
RESULT_KEYS = ("launched_chat_id", "plan_id", "step_id", "auto_advance_enabled")
LIMITS = {"text": MAX_TEXT_BYTES, "reason": MAX_REASON_BYTES, "model": MAX_MODEL_BYTES, "effort": MAX_EFFORT_BYTES,
          "title": MAX_TITLE_BYTES, "prompt": MAX_PROMPT_BYTES, "acceptance_criteria": MAX_CRITERIA_BYTES, "summary": MAX_SUMMARY_BYTES,
          "project": MAX_PROJECT_BYTES}


def _value(key, value, clearable=()):
    if key in BOOLEANS:
        if not isinstance(value, bool):
            raise ValueError(f"{key} must be a boolean")
        return value
    if not isinstance(value, str):
        raise ValueError(f"{key} must be a string")
    if key in ("chat_id", "after_chat_id"):
        chat = value.strip().removeprefix(REFERENCE)
        if not CHAT_ID.fullmatch(chat):
            raise ValueError(f"{key} must be one chat ID, not a title")
        return chat
    if key in IDENTIFIERS:
        if not CHAT_ID.fullmatch(value.strip()):
            raise ValueError(f"{key} must be one ID, not a title")
        return value.strip()
    if key == "request_id":
        if not REQUEST_ID.fullmatch(value.strip()):
            raise ValueError("request_id must be the ID from list_pending_access_requests")
        return value.strip()
    if key == "decision":
        if value not in DECISIONS:
            raise ValueError("decision must be allow_once or deny")
        return value
    if key == "priority":
        if value not in PRIORITIES:
            raise ValueError("priority must be normal or back_of_queue")
        return value
    try:
        size = len(value.encode("utf-8"))
    except UnicodeEncodeError:
        raise ValueError(f"{key} is not valid text") from None
    if key in clearable and not value.strip():
        return ""
    if not value.strip() or size > LIMITS[key]:
        raise ValueError(f"{key} must have 1 to {LIMITS[key]} UTF-8 bytes")
    return value if key in MULTILINE else value.strip()


def validated(name, arguments):
    allowed = ARGUMENTS[name]
    if arguments.keys() - allowed.keys():
        raise ValueError("Unexpected arguments")
    missing = [key for key, required in allowed.items() if required and key not in arguments]
    if missing:
        raise ValueError("Missing arguments: " + ", ".join(missing))
    if name == "set_chat_model" and not {"model", "effort"} & arguments.keys():
        raise ValueError("Pass model, effort or both")
    if name == "update_plan_step" and arguments.keys() <= {"plan_id", "step_id", "reason"}:
        raise ValueError("Pass at least one field to change")
    if name == "queue_plan" and ("after_plan_id" in arguments) == ("after_chat_id" in arguments):
        raise ValueError("Pass exactly one of after_plan_id and after_chat_id")
    return {key: _value(key, value, CLEARABLE.get(name, ())) for key, value in arguments.items()}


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
    result = {key: answer[key] for key in RESULT_KEYS if answer.get(key) is not None}
    chat = {"chat_id": values["chat_id"]} if "chat_id" in values else {}
    return {"status": status, **chat, **result, **subject, "message": message}
