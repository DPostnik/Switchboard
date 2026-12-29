"""Autonomy self-check of the running Switchboard app (`run_autonomy_self_check`).

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
It checks the arguments, leaves one request for the app and reads the status files that the app writes; the app starts the
check itself. No argument is a path or a command.
"""
import sys

sys.dont_write_bytecode = True

import json
import os
import re
import stat
import time

ACTIONS = ("run", "status")
SCENARIOS = ("all", "green_pipeline", "yellow_branch_ready", "red_non_blocking", "self_healing_priority")
RUN_ID = re.compile(r"[0-9a-f-]{8,64}")
MAX_STATUS_BYTES = 262_144
# Together with the longest wait this stays below the 90 s after which the agent CLIs give up on a tool.
HANDSHAKE_SECONDS = 15.0
MAX_WAIT_SECONDS = 60
DEFAULT_WAIT_SECONDS = 45
POLL_SECONDS = 0.25
REFUSALS = {
    "rig_busy": "Another self-check is running. Read it with action=status.",
    "heavy_slot_busy": "All heavy slots of this Mac are busy. Try again later.",
    "restart_pending": "The app is about to restart. Try again after the restart.",
}

TOOL = {
    "name": "run_autonomy_self_check",
    "description": "Check the autonomous delivery of the running Switchboard build on a small temporary repository: real executor, "
                   "tests in the sandbox without network, protected paths and local git; scripted worker and reviewer, no model "
                   "tokens. action=run starts one check in a heavy slot and waits up to wait_seconds; while it is running, "
                   "call action=status with its run_id. A restart aborts it.",
    "inputSchema": {"type": "object", "properties": {
        "action": {"type": "string", "enum": list(ACTIONS), "description": "Default run"},
        "scenario": {"type": "string", "enum": list(SCENARIOS), "description": "Only for run; default all"},
        "run_id": {"type": "string", "description": "Only for status; default the latest run"},
        "wait_seconds": {"type": "integer", "minimum": 0, "maximum": MAX_WAIT_SECONDS, "description": "Default 45"},
    }, "additionalProperties": False},
    "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False},
}


def validated(arguments):
    if arguments.keys() - TOOL["inputSchema"]["properties"].keys():
        raise ValueError("Unexpected arguments")
    action = arguments.get("action", "run")
    if action not in ACTIONS:
        raise ValueError("action must be run or status")
    if action == "status" and "scenario" in arguments:
        raise ValueError("scenario is only for action=run")
    if action == "run" and "run_id" in arguments:
        raise ValueError("run_id is only for action=status")
    scenario = arguments.get("scenario", "all")
    if scenario not in SCENARIOS:
        raise ValueError("scenario must be one of: " + ", ".join(SCENARIOS))
    run_id = arguments.get("run_id")
    if run_id is not None and not (isinstance(run_id, str) and RUN_ID.fullmatch(run_id)):
        raise ValueError("run_id must be the ID from action=run")
    wait = arguments.get("wait_seconds", DEFAULT_WAIT_SECONDS)
    if type(wait) is not int or not 0 <= wait <= MAX_WAIT_SECONDS:
        raise ValueError(f"wait_seconds must be an integer from 0 to {MAX_WAIT_SECONDS}")
    return action, scenario, run_id, wait


def read_status(folder, run_id):
    """The status of a run, or of the latest one; None when there is none."""
    path = os.path.join(folder, "runs", f"{run_id}.status.json") if run_id else os.path.join(folder, "latest.status.json")
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    with os.fdopen(descriptor, "rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > MAX_STATUS_BYTES:
            raise ValueError("Invalid status file")
        value = json.loads(stream.read(MAX_STATUS_BYTES + 1))
    if not isinstance(value, dict):
        raise ValueError("Invalid status file")
    return value


def wait_for_end(folder, run_id, seconds):
    deadline = time.monotonic() + seconds
    while True:
        status = read_status(folder, run_id)
        if status is None:
            raise ValueError("No self-check has this run_id" if run_id else "No self-check has run yet")
        remaining = deadline - time.monotonic()
        if status.get("status") != "running" or remaining <= 0:
            return status
        # A newer run must not take the place of the one that was found first.
        run_id = run_id or status.get("run_id")
        time.sleep(min(POLL_SECONDS, remaining))


def call(options, arguments, exchange):
    """`exchange` is the mailbox of `archive.py`: one request file, one answer, no second attempt."""
    action, scenario, run_id, wait = validated(arguments)
    folder = options.autonomy_self_check
    if action == "run":
        try:
            answer = exchange(folder, {"sourceChatID": options.chat, "scenario": scenario}, HANDSHAKE_SECONDS)
        except RuntimeError:
            raise RuntimeError("Switchboard did not answer the request in time. Look with action=status before another run.") from None
        if answer.get("ok") is not True:
            error = str(answer.get("error"))
            details = ", ".join(f"{key}={answer[key]}" for key in ("run_id", "scenario") if answer.get(key))
            raise ValueError(f"{error}: {REFUSALS.get(error, 'The self-check did not start.')}" + (f" ({details})" if details else ""))
        run_id = answer["run_id"]
    return wait_for_end(folder, run_id, wait)
