"""App-owned offload of old chat sessions to Google Drive (`cold_offload`).

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
It checks the arguments, writes one request file and waits for the app's answer; the app checks the chat and does the work.
"""
import sys

sys.dont_write_bytecode = True

# `ColdOffloadControlRequest.Action` in the app.
ACTIONS = ("status", "run", "cancel", "reset_skipped")

TOOL = {
    "name": "cold_offload",
    "description": "Offload of old, inactive chat sessions to Google Drive, for all projects. status (default) only reads; run starts "
                   "a full offload in the background and returns at once; cancel stops it; reset_skipped lets the next run retry chats "
                   "the app gave up on. Change anything only on the user's explicit request in this conversation.",
    "inputSchema": {"type": "object", "properties": {
        "action": {"type": "string", "enum": list(ACTIONS)},
        "include_pending_retries": {"type": "boolean", "description": "With reset_skipped: also chats that wait for a retry"},
    }, "additionalProperties": False},
    "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True},
}


def call(options, arguments, exchange, timeout=40.0, poll_interval=0.1):
    if arguments.keys() - TOOL["inputSchema"]["properties"].keys():
        raise ValueError("Unexpected arguments")
    action = arguments.get("action", "status")
    if action not in ACTIONS:
        raise ValueError("action must be one of: " + ", ".join(ACTIONS))
    payload = {"sourceChatID": options.chat, "action": action}
    if "include_pending_retries" in arguments:
        if not isinstance(arguments["include_pending_retries"], bool):
            raise ValueError("include_pending_retries must be a boolean")
        payload["includePendingRetries"] = arguments["include_pending_retries"]
    answer = exchange(options.cold_offload_control, payload, timeout, poll_interval)
    if answer.get("status") not in ("done", "unchanged"):
        raise ValueError(str(answer.get("message") or answer.get("status")))
    return {"status": answer["status"], "message": answer.get("message", ""), "cold_offload": answer["coldOffload"]}
