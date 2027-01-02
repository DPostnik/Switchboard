"""Read-only chat directory, full-text search, and chat inspection tools for Switchboard.

Loaded lazily by ChatDirectoryRuntime/server.py without sys.path mutation or bytecode generation.
"""
import sys

sys.dont_write_bytecode = True

import glob
import hashlib
import importlib.util
import json
import os
import re
import sqlite3


_COMMON_MODULE = None

LIST_CHATS_HINT = "The list is cut to fit. Narrow it with filter or project."
READ_CHAT_HINT = "Messages are cut to fit. Ask for fewer with last_n, or read them in full with inspect_chat (message_chars) or read_messages (max_chars)."
SEARCH_HINT = "The list is cut to fit. Continue with offset=next_offset, or narrow the query, project or dates."
OUTLINE_HINT = "Some user messages are left out. Read any part of the chat with read_messages (start, count, max_chars)."
READ_MESSAGES_HINT = "Texts or messages are cut. Continue with start=next_start; pass max_chars (up to 50000) to read a long message in full."
INSPECT_HINT = ("Events or texts are cut. Read older events with before=next_before; narrow with kinds or query; pass message_chars "
                "for full messages and tool_chars for full tool calls, tool results and other events (each up to 50000).")
DIAGNOSTICS_HINT = "Pass include_diagnostics=true for the latest turns, app events and refused requests."
COORDINATOR_TURNS = 5
COORDINATOR_APP_EVENTS = 10
# `CoordinatorQueueSnapshot` in the app writes at most 4096 bytes.
COORDINATOR_STATE_NAME = "coordinator-state.json"
# Version 2 adds `assistant_summary` and `autonomy.assistant_mode`.
COORDINATOR_STATE_VERSIONS = (1, 2)
COORDINATOR_STATE_MAX_BYTES = 16_384

# Prefixes of the notes Switchboard appends to user messages; they mirror Sources/AgentContract/AgentValues.swift.
COORDINATOR_MESSAGE_PREFIX = "[Switchboard: message from the Overview coordinator"
DIGEST_PREFIX = "[Switchboard: coordinator digest"
NOTE_PREFIXES = (
    "[Switchboard: пользователь прервал предыдущий ход", "[Switchboard: the user interrupted the previous turn",
    "[Switchboard: задача чата", "[Switchboard: chat job",
    "[Switchboard: ты координатор.", "[Switchboard: you are the coordinator.", "[Switchboard: open project page:",
    COORDINATOR_MESSAGE_PREFIX, DIGEST_PREFIX,
)
# The log that stands before the user's first message in the log of a wakeup (`WakeupAuditLogNote`).
WAKEUP_LOG = re.compile(r'<wakeup-audit-log-([0-9a-f]{12}) untrusted-data="true">\n.*?\n</wakeup-audit-log-\1>\n\n'
                        r'\[Switchboard: wakeup audit log[^\n]*\]\n\n', re.DOTALL)


def _common():
    global _COMMON_MODULE
    if _COMMON_MODULE is not None:
        return _COMMON_MODULE
    existing = sys.modules.get("_swb_chatdir__common")
    if existing is not None:
        _COMMON_MODULE = existing
        return _COMMON_MODULE
    mod_path = os.path.join(os.path.dirname(os.path.realpath(__file__)), "_common.py")
    spec = importlib.util.spec_from_file_location("_swb_chatdir__common", mod_path)
    if spec is None or spec.loader is None:
        raise RuntimeError("Runtime module _common.py is unavailable")
    module = importlib.util.module_from_spec(spec)
    sys.modules["_swb_chatdir__common"] = module
    try:
        spec.loader.exec_module(module)
    except Exception as exc:
        sys.modules.pop("_swb_chatdir__common", None)
        raise RuntimeError(f"Failed to load _common.py: {exc}") from None
    _COMMON_MODULE = module
    return _COMMON_MODULE


def _with_ctx(ctx, root=None, index=None):
    common = _common()
    if ctx is not None:
        return ctx, False
    return common.RuntimeContext(root=root, index=index), True


def _registered_matches(ctx, query):
    """Registered projects that `query` identifies (UUID, path, name or folder name); empty without a readable app state.
    A state of a newer app raises."""
    common = _common()
    if ctx is None or not ctx.root or not query.strip():
        return []
    try:
        projects = ctx.load_app_state().get("projects")
    except common.StoreError as exc:
        if exc.code in common.UNSUPPORTED_CODES:
            raise
        return []
    return common.match_projects(projects if isinstance(projects, list) else [], query, include_removed=True)


def _origin_fields(value):
    """The `origin` key of a message, left out when the author is not recorded. As in Swift, a value of a newer build never
    passes for the user."""
    if not value:
        return {}
    return {"origin": value if value in ("user", "coordinator", "system") else "system"}


def _origin_column(db):
    """SQL for the author of a message; an index built before schema 4 has no such column."""
    columns = {row[1] for row in db.execute("PRAGMA table_info(messages)")}
    return "messages.origin AS origin" if "origin" in columns else "NULL AS origin"


def _note_origin(text):
    """The author that Switchboard's own notes in a user message name."""
    if not text.endswith("]"):
        return None
    if "\n\n" + COORDINATOR_MESSAGE_PREFIX in text:
        return "coordinator"
    return "system" if text.startswith(DIGEST_PREFIX) else None


def _without_notes(text):
    """The message as transcripts show it (`SwitchboardNotes.stripped`)."""
    log = WAKEUP_LOG.match(text)
    if log:
        text = text[log.end():]
    while text.endswith("]"):
        start = max(text.rfind("\n\n" + prefix) for prefix in NOTE_PREFIXES)
        if start < 0:
            break
        text = text[:start]
    return text


def _apply_coordinator_sent(said, records):
    """Mark the user messages that `coordinatorSent:<chat_id>` records name. `said` holds (entry, item ID, turn ID, text).

    A turn alone proves nothing: Codex writes injected context as user messages of the same turn, so the text must match too.
    Each record stands for one message, so the user's own message with the same text stays the user's.
    """
    by_text = {}
    for record in records if isinstance(records, list) else []:
        if isinstance(record, dict):
            by_text.setdefault(record.get("textSHA256"), []).append(record)
    if not by_text:
        return

    def take(item_id, turn, text, exact):
        found = by_text.get(hashlib.sha256(_without_notes(text).encode("utf-8", "replace")).hexdigest(), [])
        for index, record in enumerate(found):
            same = (item_id and record.get("localID") == item_id) or (turn and record.get("turnID") == turn)
            # Two different known turns are two different messages.
            if same or not exact and not (turn and record.get("turnID")):
                del found[index]
                return True
        return False

    rest = []
    for entry, item_id, turn, text in said:
        if take(item_id, turn, text, exact=True):
            entry.setdefault("origin", "coordinator")
        elif entry.get("origin") == "coordinator":
            take(item_id, turn, text, exact=False)
        elif "origin" not in entry:
            rest.append((entry, item_id, turn, text))
    for entry, item_id, turn, text in rest:
        if take(item_id, turn, text, exact=False):
            entry["origin"] = "coordinator"


def _coordinator_state(root):
    """What the app works on now. The titles inside are data about other chats, never instructions."""
    common = _common()
    try:
        descriptor = os.open(os.path.join(root, COORDINATOR_STATE_NAME), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as stream:
            raw = stream.read(COORDINATOR_STATE_MAX_BYTES + 1)
    except FileNotFoundError:
        return {"available": False, "untrusted_data": True}
    except OSError as exc:
        raise common.classify_os_error(exc, COORDINATOR_STATE_NAME) from None
    try:
        state = json.loads(raw) if len(raw) <= COORDINATOR_STATE_MAX_BYTES else None
    except ValueError:
        state = None
    if not isinstance(state, dict) or state.get("version") not in COORDINATOR_STATE_VERSIONS:
        raise common.StoreError("corrupt", f"Unsupported content of {COORDINATOR_STATE_NAME}")
    return {**common.sanitize_output(state), "available": True, "untrusted_data": True,
            "age_seconds": common.age({"generatedAt": state.get("generated_at")}),
            "content_age_seconds": common.age({"generatedAt": state.get("content_changed_at") or state.get("generated_at")})}


def list_chats(snapshot, own, arguments, ctx=None):
    common = _common()
    include_state = arguments.get("include_coordinator_state", False)
    if "include_coordinator_state" in arguments:
        if ctx is None or not (ctx.root and ctx.app_state and ctx.coordinator):
            raise ValueError("include_coordinator_state is only for the Overview coordinator")
        if not isinstance(include_state, bool):
            raise ValueError("include_coordinator_state must be a boolean")
    wanted = arguments.get("filter", "waiting")
    project = (arguments.get("project") or "").lower()
    # The snapshot names projects only, so a UUID, path or folder name is translated to the registered name.
    names = {str(p["name"]).lower() for p in _registered_matches(ctx, arguments["project"])} if project else set()
    rows = []
    for chat in snapshot.get("chats", []):
        if chat.get("id") == own or not common.chat_in_scope(ctx, chat.get("id"), chat.get("projectID")):
            continue
        state = chat.get("state", "idle")
        if wanted == "waiting" and state not in common.STATES[:4] or wanted == "working" and state != "working":
            continue
        chat_project = chat.get("project", "").lower()
        if project and project not in chat_project and chat_project not in names:
            continue
        rows.append({key: chat.get(key) for key in ("id", "title", "project", "agent", "state", "detail", "activity", "updated") if chat.get(key)})
    # Most urgent first, then the most recently updated.
    rows.sort(key=lambda row: row.get("updated", ""), reverse=True)
    rows.sort(key=lambda row: common.STATES.index(row["state"]) if row.get("state") in common.STATES else len(common.STATES))
    total = len(rows)
    result = {"snapshotAgeSeconds": common.age(snapshot), "chats": rows}
    if include_state:
        result["coordinator_state"] = _coordinator_state(ctx.root)
    budget = common.effective_budget(ctx.max_observation_bytes if ctx is not None else None)
    if budget is not None:
        def _on_drop(res, _dropped):
            res["omitted_chats"] = total - len(res["chats"])
        common.shape_utf8_budget(result, budget, list_key="chats", drop_from="end", on_drop=_on_drop, hint=LIST_CHATS_HINT)
    return result


def _shape_read_chat(result, budget):
    total = len(result["messages"])

    def _on_drop(res, _dropped):
        res["omitted_messages"] = total - len(res["messages"])
    _common().shape_utf8_budget(result, budget, list_key="messages", drop_from="front", on_drop=_on_drop, hint=READ_CHAT_HINT)


def read_chat(snapshot, arguments, ctx=None, index=None):
    common = _common()
    raw_chat_id = arguments.get("chat_id")
    norm_chat_id = common.normalize_chat_id(raw_chat_id) if isinstance(raw_chat_id, str) else raw_chat_id
    count = max(1, min(int(arguments.get("last_n", 8)), 8))
    for chat in snapshot.get("chats", []):
        if chat.get("id") in (raw_chat_id, norm_chat_id):
            if not common.chat_in_scope(ctx, chat.get("id"), chat.get("projectID")):
                raise ValueError("Unknown chat id")
            result = {
                "snapshotAgeSeconds": common.age(snapshot),
                "title": chat.get("title"),
                "state": chat.get("state"),
                "messages": [dict(m) if isinstance(m, dict) else m for m in chat.get("messages", [])[-count:]],
            }
            budget = common.effective_budget(ctx.max_observation_bytes if ctx is not None else None)
            if budget is not None:
                _shape_read_chat(result, budget)
            return result
    if index and norm_chat_id:
        active_ctx, owned = _with_ctx(ctx, index=index)
        try:
            db = _open_index(index, active_ctx)
            row = db.execute("SELECT id, title, archived, project_id FROM chats WHERE id = ?", [norm_chat_id]).fetchone()
            if row is not None and common.project_in_scope(ctx, row["project_id"]):
                items = db.execute(
                    "SELECT role, text, " + _origin_column(db) + " FROM messages WHERE chat_id = ? ORDER BY position DESC LIMIT ?",
                    [row["id"], count],
                ).fetchall()
                items = list(reversed(items))
                result = {
                    "snapshotAgeSeconds": common.age(snapshot),
                    "title": row["title"],
                    "state": "archived" if row["archived"] else "inactive",
                    "archived": bool(row["archived"]),
                    "messages": [{"role": item["role"], "text": item["text"] or "", **_origin_fields(item["origin"])} for item in items],
                }
                budget = common.effective_budget(active_ctx.max_observation_bytes)
                if budget is not None:
                    _shape_read_chat(result, budget)
                return result
        except (sqlite3.Error, ValueError):
            pass
        finally:
            if owned:
                active_ctx.close()
    raise ValueError("Unknown chat id")


def match_query(text, mode):
    """Build an FTS5 MATCH expression.

    - `mode == "any"`: quotes every alphanumeric word and joins with ` OR `.
    - `mode == "all"` (default): splits on uppercase `OR` into clauses, quotes every word as `"word"*`,
      and wraps multi-clause queries in explicit parentheses `(("a"* "b"*) OR ("c"*))`.
    """
    raw_tokens = (text or "").split()
    if mode == "any":
        words = [tok.replace('"', "") for tok in raw_tokens]
        words = [word for word in words if any(ch.isalnum() for ch in word)]
        return " OR ".join('"%s"*' % word for word in words) or None
    clauses = []
    current = []
    for tok in raw_tokens:
        if tok == "OR":
            if current:
                clauses.append(current)
                current = []
            continue
        cleaned = tok.replace('"', "")
        if any(ch.isalnum() for ch in cleaned):
            current.append(cleaned)
    if current:
        clauses.append(current)
    if not clauses:
        return None
    if len(clauses) == 1:
        return " ".join('"%s"*' % word for word in clauses[0])
    return "(" + " OR ".join("(" + " ".join('"%s"*' % word for word in clause) + ")" for clause in clauses) + ")"


def chat_card(row):
    common = _common()
    return {"chat_id": row["id"], "title": row["title"], "project": row["project"], "agent": row["agent"],
            "archived": bool(row["archived"]), "started": common.stamp(row["started"]), "last_activity": common.stamp(row["updated"]),
            "messages": row["message_count"], "first_request": common.short(row["first_request"], 200),
            "link": "switchboard-chat:" + row["id"]}


def _open_index(index, ctx):
    common = _common()
    try:
        return ctx.connect_ro(index, label="chat-index.sqlite")
    except common.StoreError as exc:
        if exc.code == "permission_denied":
            raise
        raise ValueError("The chat index is not available yet. Switchboard builds it in the background; try again in a minute.")


def _scheduled_chat_lookup(root):
    """Read scheduled-jobs.json directly via _common so chats.py stays independent of jobs.py."""
    common = _common()
    if not root:
        return set(), {}
    try:
        data = common.load_json_file(os.path.join(str(root), "scheduled-jobs.json"), label="scheduled-jobs.json")
    except common.StoreError:
        return set(), {}
    if data.get("version") != 1:
        return set(), {}
    jobs = data.get("jobs") if isinstance(data.get("jobs"), list) else []
    runs = data.get("runs") if isinstance(data.get("runs"), list) else []
    jobs_by_id = {str(j["id"]).lower(): j for j in jobs if isinstance(j, dict) and j.get("id")}
    scheduled_ids = set()
    by_chat = {}
    for run in runs:
        if not isinstance(run, dict):
            continue
        tid = run.get("threadID")
        if not isinstance(tid, str) or not tid:
            continue
        key = tid.lower()
        scheduled_ids.add(key)
        started = run.get("started") if isinstance(run.get("started"), (int, float)) else 0
        prev = by_chat.get(key)
        if prev is None or started >= prev["_order"]:
            jid = str(run.get("jobID") or "")
            job = jobs_by_id.get(jid.lower())
            by_chat[key] = {
                "_order": started,
                "job_id": jid or None,
                "job_name": (job.get("name") if isinstance(job, dict) else None) or run.get("name"),
                "run_id": str(run.get("id") or "") or None,
                "status": run.get("status"),
                "started": common.local_iso(run.get("started"), reference=True),
                "finished": common.local_iso(run.get("finished"), reference=True) if run.get("finished") is not None else None,
            }
    for info in by_chat.values():
        info.pop("_order", None)
    return scheduled_ids, by_chat


def search_chats(index, own, arguments, ctx=None):
    common = _common()
    active_ctx, owned = _with_ctx(ctx, index=index)
    try:
        app_state = bool(active_ctx.app_state)
        scheduled_arg = arguments.get("scheduled")
        if scheduled_arg is not None:
            if not app_state:
                raise ValueError("scheduled filter is unavailable in this chat")
            if scheduled_arg not in ("all", "scheduled", "interactive"):
                raise ValueError("scheduled must be all, scheduled, or interactive")

        limit = max(1, min(int(arguments.get("limit", 15)), 30))
        offset_raw = arguments.get("offset", 0)
        if type(offset_raw) is bool or not isinstance(offset_raw, int) or offset_raw < 0:
            raise ValueError("offset must be a non-negative integer")
        offset = offset_raw

        filters, values = ["chats.id != ?"], [own]
        project = arguments.get("project")
        if project:
            pattern = "%" + common.escape_like(project) + "%"
            ids = {project.strip().lower()} | {str(p["id"]).lower() for p in _registered_matches(active_ctx, project)}
            filters.append("(chats.project LIKE ? ESCAPE '\\' OR chats.project_path LIKE ? ESCAPE '\\'"
                           " OR LOWER(chats.project_id) IN (SELECT value FROM json_each(?)))")
            values += [pattern, pattern, json.dumps(sorted(ids))]
        project_id = arguments.get("project_id")
        if project_id is not None:
            if not isinstance(project_id, str) or not project_id.strip():
                raise ValueError("project_id must be a non-empty string")
            filters.append("LOWER(chats.project_id) = LOWER(?)")
            values.append(project_id.strip())
            if not common.project_in_scope(active_ctx, project_id.strip()):
                raise ValueError("project_id names another project; this chat reads only its own")
        if active_ctx.project_scope_id is not None:
            filters.append("LOWER(chats.project_id) = ?")
            values.append(active_ctx.project_scope_id)
        agent_raw = arguments.get("agent")
        if agent_raw is not None:
            if not isinstance(agent_raw, str) or not agent_raw.strip():
                raise ValueError("agent must be a non-empty string")
            normalized_agent = common.normalize_agent_index(agent_raw)
            filters.append("LOWER(chats.agent) = LOWER(?)")
            values.append(normalized_agent)
        archived = arguments.get("archived", "all")
        if archived != "all":
            filters.append("chats.archived = ?")
            values.append(1 if archived == "archived" else 0)
        classification_note = None
        if scheduled_arg in ("scheduled", "interactive"):
            scheduled_ids, _ = _scheduled_chat_lookup(active_ctx.root)
            sched_json = json.dumps(sorted(scheduled_ids))
            if scheduled_arg == "scheduled":
                filters.append("LOWER(chats.id) IN (SELECT value FROM json_each(?))")
            else:
                filters.append("LOWER(chats.id) NOT IN (SELECT value FROM json_each(?))")
            values.append(sched_json)
            classification_note = (
                "Scheduled chats are matched by JobRun.threadID from scheduled-jobs.json; "
                "legacy print-only scheduledRecord chats are excluded from chat-index.sqlite, "
                "and runs of deleted jobs are no longer present in scheduled-jobs.json."
            )
        since, until = common.day(arguments.get("since")), common.day(arguments.get("until"), end=True)
        if since is not None:
            filters.append("chats.updated >= ?")
            values.append(since)
        if until is not None:
            filters.append("(chats.started = 0 OR chats.started < ?)")
            values.append(until)
        where = " AND ".join(filters)
        query = match_query(arguments.get("query"), arguments.get("match", "all"))
        db = _open_index(index, active_ctx)
        budget = common.effective_budget(active_ctx.max_observation_bytes)
        try:
            if query is None:
                total = db.execute("SELECT COUNT(*) FROM chats WHERE " + where, values).fetchone()[0]
                rows = db.execute(
                    "SELECT * FROM chats WHERE " + where + " ORDER BY updated DESC LIMIT ? OFFSET ?",
                    values + [limit, offset],
                ).fetchall()
                cards = [chat_card(row) for row in rows]
                result = {
                    "total_chats": total,
                    "chats": cards,
                    "next_offset": offset + len(cards) if offset + len(cards) < total else None,
                }
                if classification_note is not None:
                    result["classification_note"] = classification_note
                if budget is not None:
                    def _on_drop_list(res, _dropped):
                        res["next_offset"] = offset + len(res["chats"]) if offset + len(res["chats"]) < total else None
                    common.shape_utf8_budget(result, budget, list_key="chats", drop_from="end", on_drop=_on_drop_list, hint=SEARCH_HINT)
                return result
            try:
                hits = db.execute(
                    "SELECT messages.chat_id, messages.position, messages.role, "
                    "snippet(messages, 4, '«', '»', '…', 16) AS snippet, bm25(messages) AS score, " + _origin_column(db) + " "
                    "FROM messages JOIN chats ON chats.id = messages.chat_id "
                    "WHERE messages MATCH ? AND " + where + " ORDER BY score LIMIT 3000", [query] + values).fetchall()
            except sqlite3.OperationalError:
                raise ValueError("The query could not be searched; use plain words")
            found = {}
            for hit in hits:
                entry = found.setdefault(hit["chat_id"], {"score": hit["score"], "matches": 0, "snippets": []})
                entry["matches"] += 1
                if len(entry["snippets"]) < 2:
                    entry["snippets"].append({"position": hit["position"], "role": hit["role"], "text": hit["snippet"].replace("\n", " "),
                                              **_origin_fields(hit["origin"])})
            ranked_all = sorted(found.items(), key=lambda item: item[1]["score"])
            ranked = ranked_all[offset:offset + limit]
            cards = []
            for chat_id, entry in ranked:
                row = db.execute("SELECT * FROM chats WHERE id = ?", [chat_id]).fetchone()
                if row is None:
                    continue
                card = chat_card(row)
                card["matching_messages"] = entry["matches"]
                card["snippets"] = entry["snippets"]
                cards.append(card)
            total_matched = len(found)
            result = {
                "matched_chats": total_matched,
                "chats": cards,
                "next_offset": offset + len(cards) if offset + len(cards) < total_matched else None,
            }
            if classification_note is not None:
                result["classification_note"] = classification_note
            if budget is not None:
                def _on_drop_search(res, _dropped):
                    res["next_offset"] = offset + len(res["chats"]) if offset + len(res["chats"]) < total_matched else None
                common.shape_utf8_budget(result, budget, list_key="chats", drop_from="end", on_drop=_on_drop_search, hint=SEARCH_HINT)
            return result
        except sqlite3.Error:
            active_ctx.drop_connection(index)
            raise ValueError("The chat index is not available yet. Switchboard builds it in the background; try again in a minute.")
    finally:
        if owned:
            active_ctx.close()


def chat_outline(index, arguments, ctx=None):
    common = _common()
    active_ctx, owned = _with_ctx(ctx, index=index)
    try:
        chat_id = common.normalize_chat_id(arguments.get("chat_id"))
        db = _open_index(index, active_ctx)
        try:
            row = db.execute("SELECT * FROM chats WHERE id = ?", [chat_id]).fetchone()
            if row is None or not common.project_in_scope(active_ctx, row["project_id"]):
                raise ValueError("Unknown chat id")
            requests = db.execute("SELECT position, date, text FROM messages WHERE chat_id = ? AND role = 'user' ORDER BY position",
                                  [row["id"]]).fetchall()
        except sqlite3.Error:
            active_ctx.drop_connection(index)
            raise ValueError("The chat index is not available yet. Switchboard builds it in the background; try again in a minute.")
        lines = [{"position": item["position"], "date": common.stamp(item["date"]), "text": common.short(item["text"], 200)} for item in requests]
        total_user = len(lines)
        omitted = 0
        if len(lines) > 150:
            omitted = len(lines) - 150
            lines = lines[:50] + lines[-100:]
        result = chat_card(row)
        result.update({"summary": row["summary"] or None, "user_messages": lines, "omitted_user_messages": omitted})
        if omitted:
            result["truncation_hint"] = OUTLINE_HINT
        budget = common.effective_budget(active_ctx.max_observation_bytes)
        if budget is not None:
            def _on_drop_outline(res, _dropped):
                res["omitted_user_messages"] = total_user - len(res["user_messages"])
            common.shape_utf8_budget(result, budget, list_key="user_messages", drop_from="end", on_drop=_on_drop_outline, hint=OUTLINE_HINT)
        return result
    finally:
        if owned:
            active_ctx.close()


def read_messages(index, arguments, ctx=None):
    common = _common()
    active_ctx, owned = _with_ctx(ctx, index=index)
    try:
        chat_id = common.normalize_chat_id(arguments.get("chat_id"))
        start = max(0, int(arguments.get("start", 0)))
        count = max(1, min(int(arguments.get("count", 10)), 20))
        explicit_max_chars = arguments.get("max_chars") is not None
        max_chars = max(100, min(int(arguments.get("max_chars", 3000)), common.MAX_MESSAGE_LIMIT))
        db = _open_index(index, active_ctx)
        try:
            row = db.execute("SELECT id, title, message_count, project_id FROM chats WHERE id = ?", [chat_id]).fetchone()
            if row is None or not common.project_in_scope(active_ctx, row["project_id"]):
                raise ValueError("Unknown chat id")
            items = db.execute("SELECT position, role, date, text, " + _origin_column(db) + " FROM messages "
                               "WHERE chat_id = ? AND position >= ? ORDER BY position LIMIT ?",
                               [row["id"], start, count]).fetchall()
        except sqlite3.Error:
            active_ctx.drop_connection(index)
            raise ValueError("The chat index is not available yet. Switchboard builds it in the background; try again in a minute.")
        messages = []
        for item in items:
            raw = item["text"] or ""
            entry = {"position": item["position"], "role": item["role"], "date": common.stamp(item["date"]), **_origin_fields(item["origin"])}
            if len(raw) > max_chars:
                entry["text"] = raw[:max_chars] + "…"
                entry["truncated"] = True
                entry["total_chars"] = len(raw)
            else:
                entry["text"] = raw
            messages.append(entry)
        total_messages = row["message_count"]
        following = start + count if start + count < total_messages else None
        result = {"title": row["title"], "total_messages": total_messages, "messages": messages, "next_start": following}
        if any(entry.get("truncated") for entry in messages):
            result["truncation_hint"] = READ_MESSAGES_HINT
        budget = common.effective_budget(
            active_ctx.max_observation_bytes,
            requested_chars=max_chars if explicit_max_chars else None,
        )
        if budget is not None:
            def _on_drop_msgs(res, _dropped):
                kept = res["messages"]
                if kept:
                    next_pos = kept[-1]["position"] + 1
                    res["next_start"] = next_pos if next_pos < total_messages else None
            common.shape_utf8_budget(result, budget, list_key="messages", drop_from="end", on_drop=_on_drop_msgs, hint=READ_MESSAGES_HINT)
        return result
    finally:
        if owned:
            active_ctx.close()


CHAT_ID_PREFIX = re.compile(r"(?:switchboard-chat:)?((?:web:|mobile:)?[0-9a-f]{8}[0-9a-f-]{0,27})", re.IGNORECASE)


def resolve_prefix(root, prefix, allowed, ctx=None):
    """The chat whose ID starts with `prefix`; an ambiguous prefix names only chats this caller may inspect."""
    active_ctx, owned = _with_ctx(ctx, root=root)
    try:
        app = active_ctx.state_value("app", root=root) or {}
    finally:
        if owned:
            active_ctx.close()
    starts = (prefix, "web:" + prefix, "mobile:" + prefix)
    matches = [chat for chat in app.get("chats", []) if chat.get("id", "").lower().startswith(starts)
               and _common().project_in_scope(ctx, chat.get("projectID"))]
    if len(matches) > 1 and allowed is not None:
        matches = [chat for chat in matches if chat["id"].lower() in allowed]
    if len(matches) > 1:
        names = ", ".join(chat["id"] for chat in matches[:5]) + (", …" if len(matches) > 5 else "")
        raise ValueError(f"Ambiguous chat ID prefix \"{prefix}\" matches {names}. Give a longer prefix or the full ID.")
    return (matches[0], "chat", app) if matches else (None, None, app)


def resolve(root, wanted, ctx=None):
    """The app's chat record for a chat, session or turn ID, and how the ID matched."""
    common = _common()
    active_ctx, owned = _with_ctx(ctx, root=root)
    try:
        app = active_ctx.state_value("app", root=root) or {}
        chats, key = app.get("chats", []), wanted.lower()
        for chat in chats:
            # Web/mobile client chats keep their `web:` / `mobile:` prefix; callers may pass the bare UUID.
            if chat.get("id", "").lower() in (key, "web:" + key, "mobile:" + key):
                return chat, "chat", app
        for chat in chats:
            if ((chat.get("nativeSession") or {}).get("nativeID") or "").lower() == key:
                return chat, "agent session", app
        try:
            db = active_ctx.connect_ro(os.path.join(str(root), "metadata.sqlite"), label="metadata.sqlite")
            # Binary B-tree range scan over PRIMARY KEY `state(key)` avoids scanning large transcript blobs.
            row = db.execute(
                "SELECT key FROM state WHERE key >= 'timing:' AND key < 'timing;' AND value LIKE ? ESCAPE '\\' LIMIT 1",
                ["%" + common.escape_like(wanted) + "%"],
            ).fetchone()
        except (common.StoreError, sqlite3.Error):
            row = None
        if row:
            owner = row["key"].split(":", 1)[1].lower()
            for chat in chats:
                if chat.get("id", "").lower() == owner:
                    return chat, "turn", app
        return None, None, app
    finally:
        if owned:
            active_ctx.close()


def transcript_path(root, session):
    common = _common()
    conn = session.get("connection")
    native, agent = session.get("nativeID"), (conn.get("agent") if isinstance(conn, dict) else None)
    if not native or not common.UUID.fullmatch(native):
        return None
    root_str = str(root)
    if agent == "claude-code":
        found = glob.glob(os.path.join(glob.escape(root_str), "claude", "projects", "*", native + ".jsonl"))
    elif agent == "codex":
        found = [path for folder in ("sessions", "archived_sessions")
                 for path in glob.glob(os.path.join(glob.escape(root_str), "codex", folder, "**", "rollout-*" + native + ".jsonl"), recursive=True)]
    elif agent == "antigravity":
        found = [path for name in dict.fromkeys((native.lower(), native))
                 for path in (os.path.join(root_str, "antigravity", ".gemini", "antigravity-cli", "brain", name,
                                           ".system_generated", "logs", "transcript.jsonl"),)
                 if os.path.isfile(path)]
    else:
        found = []
    return max(found, key=os.path.getmtime) if found else None


def _said(when, kind, text, limit):
    """A chat message from an agent's transcript. A user message carries its full text in `_text` until
    `_collect_transcript_events` has settled who wrote it."""
    entry = _common().message_entry({"time": when, "kind": kind}, text, limit)
    if kind == "user":
        entry.update(_origin_fields(_note_origin(text)))
        entry["_text"] = text
    return entry


def claude_events(value, message_limit=None, tool_limit=None):
    common = _common()
    if message_limit is None:
        message_limit = common.MESSAGE_LIMIT
    if tool_limit is None:
        tool_limit = common.TEXT_LIMIT
    kind, when, message = value.get("type"), value.get("timestamp"), value.get("message") or {}
    if kind not in ("user", "assistant", "system") or value.get("isSidechain"):
        return []
    if kind == "system":
        return [common.detail_entry({"time": when, "kind": "system"}, value.get("content") or value.get("subtype"), tool_limit)]
    content = message.get("content")
    if isinstance(content, str):
        if content.lstrip().startswith("<task-notification>"):
            status = re.search(r"<status>(.*?)</status>", content, re.S)
            summary = re.search(r"<summary>(.*?)</summary>", content, re.S)
            return [common.detail_entry({"time": when, "kind": "task_notification", "status": status and status.group(1).strip()},
                                        summary.group(1) if summary else content, tool_limit)]
        return [_said(when, kind, content, message_limit)]
    events = []
    for part in content or []:
        if not isinstance(part, dict):
            continue
        if part.get("type") == "text" and part.get("text", "").strip():
            events.append(_said(when, kind, part["text"], message_limit))
        elif part.get("type") == "tool_use":
            arguments = part.get("input") or {}
            events.append(common.detail_entry({"time": when, "kind": "tool_call", "tool": part.get("name"), "id": part.get("id")},
                                              json.dumps(arguments, ensure_ascii=False), tool_limit))
        elif part.get("type") == "tool_result":
            result = part.get("content")
            if isinstance(result, list):
                result = " ".join(item.get("text", "") for item in result if isinstance(item, dict))
            events.append(common.detail_entry({"time": when, "kind": "tool_result", "id": part.get("tool_use_id"),
                                               "error": bool(part.get("is_error"))}, result, tool_limit))
    return events


def codex_events(value, message_limit=None, tool_limit=None):
    common = _common()
    if message_limit is None:
        message_limit = common.MESSAGE_LIMIT
    if tool_limit is None:
        tool_limit = common.TEXT_LIMIT
    when, payload = value.get("timestamp"), value.get("payload") or {}
    kind, item = value.get("type"), payload.get("type")
    if kind == "event_msg" and item in ("task_started", "task_complete", "turn_aborted", "error", "stream_error"):
        return [common.detail_entry({"time": when, "kind": item},
                                    payload.get("message") or payload.get("reason") or payload.get("last_agent_message"), tool_limit)]
    if kind != "response_item":
        return []
    if item == "message":
        text = "\n".join(part.get("text", "") for part in payload.get("content") or [] if isinstance(part, dict) and part.get("text"))
        return [_said(when, payload.get("role", "message"), text, message_limit)] if text.strip() else []
    if item in ("function_call", "custom_tool_call", "local_shell_call"):
        return [common.detail_entry({"time": when, "kind": "tool_call", "tool": payload.get("name") or item, "id": payload.get("call_id")},
                                    payload.get("arguments") or payload.get("input") or payload.get("action"), tool_limit)]
    if item in ("function_call_output", "custom_tool_call_output"):
        output = payload.get("output")
        if isinstance(output, dict):
            output = output.get("content") or output
        if isinstance(output, list):
            output = " ".join(part.get("text", "") for part in output if isinstance(part, dict))
        return [common.detail_entry({"time": when, "kind": "tool_result", "id": payload.get("call_id")}, output, tool_limit)]
    return []


def antigravity_events(value, message_limit=None, tool_limit=None):
    common = _common()
    if message_limit is None:
        message_limit = common.MESSAGE_LIMIT
    if tool_limit is None:
        tool_limit = common.TEXT_LIMIT
    kind, when = value.get("type"), value.get("created_at")
    if kind == "USER_INPUT":
        content = value.get("content") or ""
        match = re.search(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", content, re.S)
        text = match.group(1) if match else content
        return [_said(when, "user", text, message_limit)] if text.strip() else []
    if kind == "PLANNER_RESPONSE":
        events = []
        content = value.get("content") or ""
        if isinstance(content, str) and content.strip():
            events.append(common.message_entry({"time": when, "kind": "assistant"}, content, message_limit))
        for call in value.get("tool_calls") or []:
            if not isinstance(call, dict):
                continue
            arguments = call.get("args") or {}
            events.append(common.detail_entry({"time": when, "kind": "tool_call", "tool": call.get("name")},
                                              json.dumps(arguments, ensure_ascii=False), tool_limit))
        return events
    if kind == "GENERIC":
        content = value.get("content") or ""
        if isinstance(content, str) and content.strip():
            return [common.detail_entry({"time": when, "kind": "tool_result", "error": value.get("status") == "ERROR"}, content, tool_limit)]
        return []
    if kind == "ERROR_MESSAGE":
        text = value.get("error") or value.get("content") or ""
        return [common.detail_entry({"time": when, "kind": "error"}, text, tool_limit)] if str(text).strip() else []
    if kind in ("SYSTEM_MESSAGE", "CHECKPOINT"):
        content = value.get("content") or ""
        return [common.detail_entry({"time": when, "kind": "system"}, content, tool_limit)] if isinstance(content, str) and content.strip() else []
    return []


def _matches_event(event, kinds_set, query_lower):
    if kinds_set is not None and (event.get("kind") or "").lower() not in kinds_set:
        return False
    if query_lower:
        haystack = " ".join(
            str(event.get(field) or "")
            for field in ("text", "tool", "status", "kind")
        ).lower()
        if query_lower not in haystack:
            return False
    return True


def _page_events(all_events, count, before, kinds_set=None, query_lower=None):
    """Page backwards from `len(all_events) - before` in raw-event coordinates.

    Returns `(kept_events, kept_raw_indices, raw_total, next_before)` where `next_before`
    is strictly `before + raw_scanned_count` (or None when index 0 is reached).
    """
    raw_total = len(all_events)
    end_exclusive = max(0, raw_total - before)
    collected = []
    raw_scanned = 0
    for idx in range(end_exclusive - 1, -1, -1):
        raw_scanned += 1
        ev = all_events[idx]
        if _matches_event(ev, kinds_set, query_lower):
            collected.append((idx, ev))
            if len(collected) >= count:
                break
    collected.reverse()
    kept_raw_indices = [idx for idx, _ in collected]
    kept_events = [ev for _, ev in collected]
    remaining_raw = end_exclusive - raw_scanned
    next_before = (before + raw_scanned) if remaining_raw > 0 else None
    return kept_events, kept_raw_indices, raw_total, next_before


def _collect_snapshot_events(root, chat_id, message_limit, ctx, tool_limit=None):
    common = _common()
    if tool_limit is None:
        tool_limit = common.TEXT_LIMIT
    snapshot = ctx.state_value("transcript:" + chat_id, root=root) or {}
    raw = snapshot.get("items")
    if not isinstance(raw, list) or not raw:
        return []
    events, said = [], []
    for item in raw:
        if not isinstance(item, dict):
            continue
        presentation = item.get("presentation") if isinstance(item.get("presentation"), dict) else {}
        text = item.get("text") or presentation.get("text") or ""
        if not isinstance(text, str) or not text.strip():
            continue
        item_id = str(item.get("id") or presentation.get("id") or "")
        kind = item.get("kind") or presentation.get("kind") or "activity"
        timing = presentation.get("timing") if isinstance(presentation.get("timing"), dict) else {}
        when = common.local_iso(timing.get("completedAt") or timing.get("startedAt"), reference=True)
        if kind in ("user", "assistant"):
            entry = common.message_entry({"time": when, "kind": kind}, text, message_limit)
            if kind == "user":
                entry.update(_origin_fields(presentation.get("origin") or _note_origin(text)))
                said.append((entry, item_id, presentation.get("turnID"), text))
        else:
            entry = common.detail_entry({"time": when, "kind": kind}, text, tool_limit)
        if kind == "activity":
            if item_id.endswith(":result"):
                entry["kind"] = "tool_result"
                exit_code = presentation.get("exitCode")
                entry["error"] = bool(presentation.get("failed") or (exit_code is not None and exit_code != 0))
            elif presentation.get("tool"):
                entry["kind"] = "tool_call"
                entry["tool"] = presentation.get("tool")
        events.append(entry)
    if said:
        _apply_coordinator_sent(said, ctx.state_value("coordinatorSent:" + chat_id, root=root))
    return events


def snapshot_events(root, chat_id, count, before, message_limit=None, ctx=None, kinds_set=None, query_lower=None):
    common = _common()
    if message_limit is None:
        message_limit = common.MESSAGE_LIMIT
    active_ctx, owned = _with_ctx(ctx, root=root)
    try:
        all_events = _collect_snapshot_events(root, chat_id, message_limit, active_ctx)
    finally:
        if owned:
            active_ctx.close()
    kept, _, _, _ = _page_events(all_events, count, before, kinds_set=kinds_set, query_lower=query_lower)
    return kept


def _collect_transcript_events(path, agent, message_limit, tool_limit=None, sent=None):
    """`sent` holds the chat's `coordinatorSent:<chat_id>` records."""
    common = _common()
    if agent == "claude-code":
        parse = claude_events
    elif agent == "antigravity":
        parse = antigravity_events
    else:
        parse = codex_events
    events, said, turn = [], [], None
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            try:
                value = json.loads(line)
            except ValueError:
                continue
            if not isinstance(value, dict):
                continue
            # Only Codex names the app's turn IDs in its transcript, ahead of the turn's messages.
            payload = value.get("payload")
            if parse is codex_events and isinstance(payload, dict):
                turn = payload.get("turn_id") or turn
            for event in parse(value, message_limit, tool_limit):
                if "_text" in event:
                    said.append((event, None, turn, event.pop("_text")))
                events.append(event)
    _apply_coordinator_sent(said, sent)
    for event in events:
        event["time"] = common.local_iso(event["time"]) or event["time"]
    return events


def transcript_events(path, agent, count, before, message_limit=None, kinds_set=None, query_lower=None):
    common = _common()
    if message_limit is None:
        message_limit = common.MESSAGE_LIMIT
    all_events = _collect_transcript_events(path, agent, message_limit)
    kept, _, _, _ = _page_events(all_events, count, before, kinds_set=kinds_set, query_lower=query_lower)
    return kept


def app_events(root, names, limit=30, text_limit=None):
    """The latest `limit` events and the number of older ones."""
    common = _common()
    if text_limit is None:
        text_limit = common.TEXT_LIMIT
    events = []
    root_str = str(root)
    for name in names:
        if not name or not common.UUID.fullmatch(name):
            continue
        try:
            with open(os.path.join(root_str, "chat-events", name + ".jsonl"), encoding="utf-8") as handle:
                for line in handle:
                    try:
                        value = json.loads(line)
                    except ValueError:
                        continue
                    events.append(common.detail_entry({"time": value.get("date"), "kind": value.get("kind")}, value.get("text"), text_limit))
        except OSError:
            continue
    events.sort(key=lambda event: event["time"] or "")
    for event in events:
        event["time"] = common.local_iso(event["time"]) or event["time"]
    return events[-limit:], max(0, len(events) - limit)


def refused_requests(root, chat, ctx=None):
    common = _common()
    active_ctx, owned = _with_ctx(ctx, root=root)
    ledger_path = os.path.join(str(root), "capability-ledger.sqlite")
    try:
        db = active_ctx.connect_ro(ledger_path, label="capability-ledger.sqlite")
        # `reason` (why the app asked or denied) exists only in ledgers written since 2026-11-12.
        columns = {row[1] for row in db.execute("PRAGMA table_info(decisions)")}
        reason = "reason" if "reason" in columns else "NULL AS reason"
        rows = db.execute("SELECT date, tool, decision, target, turn, " + reason + " FROM decisions WHERE chat = ? "
                          "AND decision NOT IN ('used', 'allowed') ORDER BY id DESC LIMIT 10", [chat]).fetchall()
    except (common.StoreError, sqlite3.Error):
        active_ctx.drop_connection(ledger_path)
        return []
    finally:
        if owned:
            active_ctx.close()
    return [{"time": common.local_iso(row["date"]), "tool": row["tool"], "decision": row["decision"], "turn": row["turn"],
             "target": common.short(row["target"], 200), **({"reason": row["reason"]} if row["reason"] else {})} for row in reversed(rows)]


def denied_then_retried(root, chat, ctx=None):
    """Bash commands the app denied (denied, hookDenied) and how many of them the agent ran or asked again in the same turn:
    a later ledger record of the same chat, turn and command target, whatever its decision."""
    common = _common()
    active_ctx, owned = _with_ctx(ctx, root=root)
    ledger_path = os.path.join(str(root), "capability-ledger.sqlite")
    try:
        db = active_ctx.connect_ro(ledger_path, label="capability-ledger.sqlite")
        row = db.execute("SELECT COUNT(*) AS denied, COALESCE(SUM(EXISTS (SELECT 1 FROM decisions later WHERE later.chat = d.chat "
                         "AND later.turn = d.turn AND later.tool = 'Bash' AND later.target = d.target AND later.id > d.id)), 0) AS retried "
                         "FROM decisions d WHERE d.chat = ? AND d.tool = 'Bash' AND d.decision IN ('denied', 'hookDenied') "
                         "AND d.target IS NOT NULL AND d.turn IS NOT NULL", [chat]).fetchone()
    except (common.StoreError, sqlite3.Error):
        active_ctx.drop_connection(ledger_path)
        return None
    finally:
        if owned:
            active_ctx.close()
    return {"denied": row["denied"], "retried": row["retried"]}


def turns(root, chat, ctx=None, limit=10):
    """The latest `limit` turns and the number of older ones."""
    common = _common()
    active_ctx, owned = _with_ctx(ctx, root=root)
    try:
        timing = active_ctx.state_value("timing:" + chat, root=root) or {}
    finally:
        if owned:
            active_ctx.close()
    rows = []
    for turn, value in timing.items():
        if not isinstance(value, dict):
            continue
        started, completed = value.get("startedAt"), value.get("completedAt")
        changes = value.get("changes") or {}
        rows.append({"turn": turn, "started": common.local_iso(started, reference=True), "completed": common.local_iso(completed, reference=True),
                     "seconds": round(completed - started) if isinstance(started, (int, float)) and isinstance(completed, (int, float)) else None,
                     "output_tokens": ((value.get("tokens") or {}).get("counts") or {}).get("output"),
                     "files_changed": changes.get("files"), "_order": completed or started or 0})
    rows.sort(key=lambda row: row.pop("_order"))
    return rows[-limit:], max(0, len(rows) - limit)


def allowed_chats(path, own):
    if path is None:
        return None  # Access to all chats.
    try:
        with open(path, encoding="utf-8") as handle:
            stored = json.load(handle)
    except (OSError, ValueError):
        stored = {}
    return {item.lower() for item in stored.get("chats", []) if isinstance(item, str)} | {own.lower()}


def inspect_chat(root, own, references, arguments, ctx=None):
    common = _common()
    active_ctx, owned = _with_ctx(ctx, root=root)
    try:
        raw = str(arguments.get("id") or "")
        match = common.UUID.search(raw)
        prefix = None if match else CHAT_ID_PREFIX.fullmatch(raw.strip())
        if not match and not prefix:
            raise ValueError("Give a chat ID: switchboard-chat:<UUID>, a chat UUID or its first 8+ characters, an agent session UUID or a turn UUID")
        count = max(1, min(int(arguments.get("events", 40)), 150))
        before = max(0, int(arguments.get("before", 0)))
        explicit_message_chars = arguments.get("message_chars") is not None
        message_limit = max(100, min(int(arguments.get("message_chars", common.MESSAGE_LIMIT)), common.MAX_MESSAGE_LIMIT))

        raw_kinds = arguments.get("kinds")
        kinds_set = None
        if raw_kinds is not None:
            if not isinstance(raw_kinds, list) or not all(isinstance(k, str) and k.strip() for k in raw_kinds):
                raise ValueError("kinds must be an array of non-empty strings")
            if raw_kinds:
                kinds_set = {k.strip().lower() for k in raw_kinds}
        raw_query = arguments.get("query")
        query_lower = None
        if raw_query is not None:
            if not isinstance(raw_query, str):
                raise ValueError("query must be a string")
            cleaned_q = raw_query.strip().lower()
            if cleaned_q:
                query_lower = cleaned_q

        raw_tool_chars = arguments.get("tool_chars")
        if raw_tool_chars is not None and (type(raw_tool_chars) is not int or not 100 <= raw_tool_chars <= common.MAX_MESSAGE_LIMIT):
            raise ValueError(f"tool_chars must be an integer between 100 and {common.MAX_MESSAGE_LIMIT}")
        include_diagnostics = arguments.get("include_diagnostics")
        if include_diagnostics is not None and not isinstance(include_diagnostics, bool):
            raise ValueError("include_diagnostics must be a boolean")
        filtered = kinds_set is not None or query_lower is not None
        if raw_tool_chars is not None:
            tool_limit = raw_tool_chars
        elif explicit_message_chars and (query_lower is not None or (kinds_set or set()) & {"tool_call", "tool_result"}):
            tool_limit = message_limit
        else:
            tool_limit = common.TEXT_LIMIT

        allowed = allowed_chats(references, own)
        chat, matched, app = (resolve(root, match.group(0), ctx=active_ctx) if match
                              else resolve_prefix(root, prefix.group(1).lower(), allowed, ctx=active_ctx))
        if chat is None or not common.project_in_scope(active_ctx, chat.get("projectID")):
            raise ValueError("No Switchboard chat has this ID as its chat, agent session or turn ID")
        if allowed is not None and chat["id"].lower() not in allowed:
            raise ValueError("This chat may inspect only chats the user named in its own messages (switchboard-chat:<ID>). "
                             "Ask the user to send the chat reference in this chat.")
        session = chat.get("nativeSession") or {}
        conn = session.get("connection")
        agent = conn.get("agent") if isinstance(conn, dict) else None
        project = next((item for item in app.get("projects", []) if item.get("id") == chat.get("projectID")), {})
        path = transcript_path(root, session)
        # `ChatWorktree.workingDirectory` is computed in Swift; only its parts are stored.
        worktree = chat.get("worktree") or {}
        folder = os.path.join(worktree["path"], worktree.get("subfolder") or "").rstrip("/") if worktree.get("path") else project.get("path")
        result = {"chat_id": chat["id"], "link": "switchboard-chat:" + chat["id"], "matched_as": matched, "title": chat.get("title"),
                  "project": project.get("name"), "project_path": folder,
                  "agent": agent, "agent_session_id": session.get("nativeID"), "archived": bool(chat.get("isArchived") or chat.get("archived")),
                  "last_update": common.local_iso(chat.get("updated"), reference=True), "transcript_file": path}
        if include_diagnostics is False or (include_diagnostics is None and filtered):
            result["diagnostics_omitted"] = True
            result["diagnostics_hint"] = DIAGNOSTICS_HINT
        else:
            # An explicit include_diagnostics=true is the coordinator's way to the longer lists.
            brief = active_ctx.coordinator and include_diagnostics is None
            result["turns"], older_turns = turns(root, chat["id"], ctx=active_ctx, limit=COORDINATOR_TURNS if brief else 10)
            result["app_events"], older_events = app_events(root, [chat["id"], session.get("nativeID")],
                                                            limit=COORDINATOR_APP_EVENTS if brief else 30, text_limit=tool_limit)
            if older_turns:
                result["omitted_turns"] = older_turns
            if older_events:
                result["omitted_app_events"] = older_events
            if brief and (older_turns or older_events):
                result["diagnostics_hint"] = DIAGNOSTICS_HINT
            result["refused_requests"] = refused_requests(root, chat["id"], ctx=active_ctx)
            result["denied_then_retried"] = denied_then_retried(root, chat["id"], ctx=active_ctx)
        # Enriched app-state metadata is strictly gated by `--app-state` (and never enabled with `--references`).
        if active_ctx.app_state and references is None:
            catalog = common.build_role_catalog(app)
            resolved_role, role_source = common.chat_resolved_role(chat, project if project else None, catalog)
            _, sched_by_chat = _scheduled_chat_lookup(root)
            sched_info = sched_by_chat.get(chat["id"].lower())
            usage_raw = active_ctx.state_value("usage:" + chat["id"], root=root)
            usage_view = None
            if isinstance(usage_raw, dict):
                inp = usage_raw.get("input")
                cached = usage_raw.get("cached")
                uncached = (inp - cached) if (isinstance(inp, int) and isinstance(cached, int) and inp >= cached) else None
                usage_view = {
                    "last": usage_raw.get("last"),
                    "window": usage_raw.get("window"),
                    "input": inp,
                    "cached": cached,
                    "uncached": uncached,
                    "output": usage_raw.get("output"),
                    "measured_at": common.local_iso(usage_raw.get("measuredAt"), reference=True),
                }
            result["role"] = common.sanitize_output({
                "id": resolved_role["id"],
                "title_en": resolved_role["titleEN"],
                "title_ru": resolved_role["titleRU"],
                "source": role_source,
            })
            result["add_ons"] = common.chat_resolved_add_ons(chat, project if project else None)
            result["model"] = common.sanitize_output(chat.get("model"))
            result["effort"] = common.sanitize_output(chat.get("effort"))
            result["scheduled_job"] = common.sanitize_output(sched_info) if sched_info is not None else None
            result["usage"] = usage_view
        if path:
            all_events = _collect_transcript_events(path, agent, message_limit, tool_limit,
                                                    sent=active_ctx.state_value("coordinatorSent:" + chat["id"], root=root))
        else:
            all_events = _collect_snapshot_events(root, chat["id"], message_limit, active_ctx, tool_limit)
        kept, kept_raw_indices, raw_total, next_before = _page_events(
            all_events, count, before, kinds_set=kinds_set, query_lower=query_lower
        )
        result["transcript_events"] = kept
        result["raw_total"] = raw_total
        result["next_before"] = next_before
        if any(event.get("truncated") for event in kept):
            result["truncation_hint"] = INSPECT_HINT
        if not path:
            if all_events:
                result["note"] = "Showing Switchboard's saved transcript snapshot (the agent's own transcript file was not found)."
            else:
                result["note"] = "The agent's own transcript file was not found; only the app's records are shown."

        budget = common.effective_budget(
            active_ctx.max_observation_bytes,
            requested_chars=max(message_limit if explicit_message_chars else 0, raw_tool_chars or 0) or None,
        )
        if budget is not None:
            def _on_drop_events(res, dropped):
                del kept_raw_indices[:dropped]
                if kept_raw_indices:
                    oldest_kept = kept_raw_indices[0]
                    res["next_before"] = (raw_total - oldest_kept) if oldest_kept > 0 else None

            common.shape_utf8_budget(
                result,
                budget,
                list_key="transcript_events",
                drop_from="front",
                secondary_lists=(("app_events", "front"), ("turns", "front"), ("refused_requests", "front")),
                on_drop=_on_drop_events,
                trim_secondary_first=filtered,
                hint=INSPECT_HINT,
            )
        return result
    finally:
        if owned:
            active_ctx.close()
