"""App-owned auto-archive setting (`configure_auto_archive`).

Standalone sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
It checks the arguments, writes one request file and waits for the app's answer; the app checks the chat and changes the setting.
"""
import sys

sys.dont_write_bytecode = True

# `AutoArchiveTimeout` in the app.
TIMEOUT_MINUTES = (20, 60, 240, 1440, 4320)

TOOL = {
    "name": "configure_auto_archive",
    "description": "Read or change how Switchboard archives finished, inactive chats, for all projects. Without arguments it only "
                   "reads. Change it only on the user's explicit request in this conversation.",
    "inputSchema": {"type": "object", "properties": {
        "enabled": {"type": "boolean", "description": "Turn auto-archiving on or off"},
        "timeout_minutes": {"type": "integer", "enum": list(TIMEOUT_MINUTES), "description": "Inactivity before a chat is archived"},
    }, "additionalProperties": False},
    "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True},
}


def call(options, arguments, exchange, timeout=20.0, poll_interval=0.1):
    if arguments.keys() - TOOL["inputSchema"]["properties"].keys():
        raise ValueError("Unexpected arguments")
    payload = {"sourceChatID": options.chat}
    if "enabled" in arguments:
        if not isinstance(arguments["enabled"], bool):
            raise ValueError("enabled must be a boolean")
        payload["enabled"] = arguments["enabled"]
    if "timeout_minutes" in arguments:
        minutes = arguments["timeout_minutes"]
        if type(minutes) is not int or minutes not in TIMEOUT_MINUTES:
            raise ValueError("timeout_minutes must be one of: " + ", ".join(map(str, TIMEOUT_MINUTES)))
        payload["timeoutMinutes"] = minutes
    answer = exchange(options.auto_archive_control, payload, timeout, poll_interval)
    if answer.get("status") not in ("done", "unchanged"):
        raise ValueError(str(answer.get("message") or answer.get("status")))
    return {"enabled": answer["enabled"], "timeout_minutes": answer["timeoutMinutes"], "timeout_label": answer["timeoutLabel"],
            "status": answer["status"], "message": answer.get("message", "")}
