"""Shared read-only runtime context, SQLite connection cache, and helpers for ChatDirectoryRuntime.

Standard library only (Python 3.9+). Never mutates sys.path or writes bytecode.
"""
import sys

sys.dont_write_bytecode = True

import contextlib
import errno
import json
import os
import re
import sqlite3
import zlib
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
REFERENCE_DATE = 978307200  # Seconds from 1970 to 2001-01-01, the epoch of the app's stored dates.
TEXT_LIMIT = 400
MESSAGE_LIMIT = 4000
MAX_MESSAGE_LIMIT = 50000
MAX_OVERRIDE_OBSERVATION_BYTES = 220_000
# Mirrors `TranscriptBlobCodec` in the app: 0x01 + raw deflate of the JSON.
DEFLATE_MARKER = 0x01
MAX_DECODED_BLOB_BYTES = 128 * 1024 * 1024
MAX_IDENTITY_VERSION = 3
# A newer app wrote these; callers must report them instead of showing an empty chat.
UNSUPPORTED_CODES = ("unsupported_format", "unsupported_version")
STATES = ["needs-approval", "needs-answer", "failed", "unread", "working", "idle"]
PROTECTED_ID_KEYS = frozenset({
    "id",
    "chat_id",
    "project_id",
    "job_id",
    "run_id",
    "turn",
    "agent_session_id",
    "link",
    "parent_chat_reference",
})
# Reading instructions for the caller: the byte budget never shortens them.
HINT_KEYS = frozenset({"truncation_hint", "diagnostics_hint", "item_hint"})
SAFE_ID_RE = re.compile(r"^(?:switchboard-chat:)?(?:web:|mobile:|subagent:)?[A-Za-z0-9][A-Za-z0-9:_./-]{0,160}$")
REDACTIONS = [
    (re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{12,}"), r"\1 [redacted]"),
    (re.compile(r"(?i)(--?[a-z0-9_-]*(?:token|secret|password|passwd|api-?key|cookie|auth)[a-z0-9_-]*)(=|\s+)(\"[^\"]*\"|'[^']*'|\S+)"), r"\1\2[redacted]"),
    (re.compile(r"(?i)\b([a-z0-9_.-]*(?:token|secret|password|passwd|api_?key|apikey|cookie|authorization|credential)[a-z0-9_.-]*)(\s*[:=]\s*)(\"[^\"]*\"|'[^']*'|[^\s,;&]+)"), r"\1\2[redacted]"),
    (re.compile(r"(?i)\b([a-z][a-z0-9+.-]*://)[^\s/@:]+:[^\s/@]+@"), r"\1[redacted]@"),
    (re.compile(r"\b(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}"
                r"|AKIA[0-9A-Z]{16}|glpat-[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{35}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})"),
     "[redacted]"),
]
ROLE_ORDER = ("reader", "editor", "developer", "routine-operator", "operator")
ROLE_PRESETS = {
    "reader": {"id": "reader", "titleRU": "Читатель", "titleEN": "Reader", "rank": 0, "builtin": True},
    "editor": {"id": "editor", "titleRU": "Редактор", "titleEN": "Editor", "rank": 1, "builtin": True},
    "developer": {"id": "developer", "titleRU": "Разработчик", "titleEN": "Developer", "rank": 2, "builtin": True},
    "routine-operator": {"id": "routine-operator", "titleRU": "Оператор рутин", "titleEN": "Routine operator", "rank": 3, "builtin": True},
    "operator": {"id": "operator", "titleRU": "Оператор", "titleEN": "Operator", "rank": 4, "builtin": True},
}
VALID_ADD_ONS = ("mail", "userChrome")
AGENT_INDEX_ALIASES = {
    "codex": "Codex",
    "openai": "Codex",
    "claude": "Claude",
    "claude-code": "Claude",
    "claude code": "Claude",
    "anthropic": "Claude",
    "antigravity": "Antigravity",
    "agy": "Antigravity",
    "gemini": "Gemini",
    "gemini-cli": "Gemini",
    "gemini cli": "Gemini",
}
AGENT_CANONICAL_ALIASES = {
    "codex": "codex",
    "openai": "codex",
    "claude": "claude-code",
    "claude-code": "claude-code",
    "claude code": "claude-code",
    "anthropic": "claude-code",
    "antigravity": "antigravity",
    "agy": "antigravity",
    "gemini": "gemini",
    "gemini-cli": "gemini",
    "gemini cli": "gemini",
}


class StoreError(RuntimeError):
    """Typed read-only storage failure distinguishing missing files from real errors."""

    def __init__(self, code, message):
        self.code = code
        self.message = message
        text = str(message)
        super().__init__(text if text.startswith(code + ":") else f"{code}: {text}")


def classify_os_error(exc, label="store"):
    if isinstance(exc, FileNotFoundError) or getattr(exc, "errno", None) == errno.ENOENT:
        return StoreError("missing", f"{label} not found")
    if isinstance(exc, PermissionError) or getattr(exc, "errno", None) in (errno.EACCES, errno.EPERM):
        return StoreError("permission_denied", f"Permission denied reading {label}")
    return StoreError("corrupt", f"Could not read {label}: {exc}")


def classify_sqlite_error(exc, path, label="database"):
    text = str(exc).lower()
    if "locked" in text or "busy" in text:
        return StoreError("busy", f"{label} is temporarily busy")
    if "not a database" in text or "malformed" in text or "corrupt" in text or "file is encrypted" in text:
        return StoreError("corrupt", f"{label} is corrupted")
    if "unable to open" in text:
        try:
            st = os.stat(path)
            if not os.access(path, os.R_OK):
                return StoreError("permission_denied", f"Permission denied reading {label}")
            if st.st_size == 0:
                return StoreError("corrupt", f"{label} is empty or corrupted")
        except OSError as os_exc:
            return classify_os_error(os_exc, label)
        return StoreError("permission_denied", f"Unable to open {label}")
    if "no such table" in text:
        return StoreError("corrupt", f"{label} schema is missing expected table")
    return StoreError("corrupt", f"{label} error: {exc}")


def _is_json_start(data):
    return data[:64].lstrip(b" \t\r\n")[:1] in (b"{", b"[")


def decode_state_blob(raw):
    """JSON bytes of a value from metadata.sqlite: plain JSON, or 0x01 followed by raw deflate of it."""
    data = raw.encode("utf-8") if isinstance(raw, str) else raw
    if not isinstance(data, bytes) or not data:
        raise StoreError("unsupported_format", "Unsupported value in metadata.sqlite")
    if data[0] == DEFLATE_MARKER:
        inflater = zlib.decompressobj(-15)
        try:
            data = inflater.decompress(data[1:], MAX_DECODED_BLOB_BYTES + 1)
        except zlib.error as exc:
            raise StoreError("unsupported_format", f"Corrupt compressed value in metadata.sqlite: {exc}") from None
        if len(data) > MAX_DECODED_BLOB_BYTES:
            raise StoreError("unsupported_format", "Compressed value in metadata.sqlite exceeds the maximum supported size")
        if not inflater.eof or inflater.unused_data:
            raise StoreError("unsupported_format", "Corrupt compressed value in metadata.sqlite")
    if not _is_json_start(data):
        raise StoreError("unsupported_format", "Unsupported value format in metadata.sqlite; a newer Switchboard may have written it")
    return data


def _load_json_blob(raw, label):
    try:
        data = json.loads(decode_state_blob(raw))
    except ValueError as exc:
        raise StoreError("corrupt", f"Corrupt {label} JSON in metadata.sqlite: {exc}") from None
    if not isinstance(data, dict):
        raise StoreError("corrupt", f"Invalid {label} state shape in metadata.sqlite")
    return data


def _is_checkpointed_wal_without_shm(resolved):
    """True when `resolved` is a readable SQLite WAL database whose -shm is absent and -wal is absent/empty.

    SQLite `?mode=ro` refuses to create a `-shm` file, so cleanly closed WAL databases (for example
    after upstream SQLite 3.54+ or clean app shutdown unlinks `-wal`/`-shm`) fail with
    `unable to open database file` unless opened with `immutable=1`.
    """
    if os.path.exists(resolved + "-shm"):
        return False
    wal_path = resolved + "-wal"
    try:
        if os.path.exists(wal_path) and os.stat(wal_path).st_size > 0:
            return False
        with open(resolved, "rb") as handle:
            header = handle.read(20)
    except OSError:
        return False
    return len(header) == 20 and header[:16] == b"SQLite format 3\x00" and header[18] == 2 and header[19] == 2


class RuntimeContext:
    """Long-lived read-only SQLite connection cache and data_version-validated state['app'] cache."""

    def __init__(self, root=None, index=None, max_observation_bytes=None, app_state=False, coordinator=False, project_scope_id=None):
        self.root = str(root) if root else None
        self.index = str(index) if index else None
        self.max_observation_bytes = max_observation_bytes
        self.app_state = bool(app_state)
        self.coordinator = bool(coordinator)
        # The only project whose chats this server shows; None for every project.
        self.project_scope_id = str(project_scope_id).lower() if project_scope_id is not None else None
        self._conns = {}  # resolved_path -> (sqlite3.Connection, identity_tuple, is_immutable)
        self._app_cache_conn = None
        self._app_cache_version = None
        self._app_cache_data = None

    def connect_ro(self, path, label="database"):
        raw = str(path)
        try:
            resolved = os.path.realpath(raw)
            st = os.stat(resolved)
        except OSError as exc:
            self.drop_connection(raw)
            raise classify_os_error(exc, label) from None

        base_identity = (st.st_dev, st.st_ino)
        full_identity = (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size)
        cached = self._conns.get(resolved)
        if cached is not None:
            conn, cached_id, is_immutable = cached
            if is_immutable:
                if cached_id == full_identity and not os.path.exists(resolved + "-shm") and not os.path.exists(resolved + "-wal"):
                    return conn
                self.drop_connection(resolved)
            else:
                if cached_id == base_identity:
                    return conn
                self.drop_connection(resolved)

        if not os.access(resolved, os.R_OK):
            raise StoreError("permission_denied", f"Permission denied reading {label}")

        uri = Path(resolved).as_uri() + "?mode=ro"
        is_immutable = False
        conn = None
        try:
            conn = sqlite3.connect(uri, uri=True, timeout=5.0)
            conn.row_factory = sqlite3.Row
            conn.execute("PRAGMA query_only = ON")
            conn.execute("PRAGMA busy_timeout = 5000")
            conn.execute("PRAGMA data_version").fetchone()
        except sqlite3.Error as exc:
            if conn is not None:
                with contextlib.suppress(Exception):
                    conn.close()
            if "unable to open" in str(exc).lower() and _is_checkpointed_wal_without_shm(resolved):
                imm_conn = None
                try:
                    imm_conn = sqlite3.connect(uri + "&immutable=1", uri=True, timeout=5.0)
                    imm_conn.row_factory = sqlite3.Row
                    imm_conn.execute("PRAGMA query_only = ON")
                    imm_conn.execute("PRAGMA data_version").fetchone()
                    conn = imm_conn
                    is_immutable = True
                except sqlite3.Error as imm_exc:
                    if imm_conn is not None:
                        with contextlib.suppress(Exception):
                            imm_conn.close()
                    raise classify_sqlite_error(imm_exc, resolved, label) from None
            else:
                raise classify_sqlite_error(exc, resolved, label) from None

        self._conns[resolved] = (conn, full_identity if is_immutable else base_identity, is_immutable)
        return conn

    def drop_connection(self, path):
        if not path:
            return
        resolved = os.path.realpath(str(path))
        entry = self._conns.pop(resolved, None)
        if entry is not None:
            conn = entry[0]
            if self._app_cache_conn is conn:
                self._app_cache_conn = None
                self._app_cache_version = None
                self._app_cache_data = None
            try:
                conn.close()
            except sqlite3.Error:
                pass

    def close(self):
        for conn, _, _ in list(self._conns.values()):
            try:
                conn.close()
            except sqlite3.Error:
                pass
        self._conns.clear()
        self._app_cache_conn = None
        self._app_cache_version = None
        self._app_cache_data = None

    def metadata_path(self, root=None):
        base = str(root) if root else self.root
        if not base:
            raise StoreError("missing", "Data root is not configured")
        return os.path.join(base, "metadata.sqlite")

    def load_app_state(self, root=None):
        db_path = self.metadata_path(root)
        conn = self.connect_ro(db_path, label="metadata.sqlite")
        try:
            version_row = conn.execute("PRAGMA data_version").fetchone()
            version = version_row[0] if version_row is not None else None
            if (
                self._app_cache_conn is conn
                and self._app_cache_version == version
                and self._app_cache_data is not None
            ):
                return self._app_cache_data
            # One read transaction: a commit between the two reads must not mix two states.
            conn.execute("BEGIN")
            try:
                data = self._read_app(conn)
            finally:
                if conn.in_transaction:
                    conn.execute("COMMIT")
        except sqlite3.Error as exc:
            self.drop_connection(db_path)
            raise classify_sqlite_error(exc, db_path, label="metadata.sqlite") from None
        self._app_cache_conn = conn
        self._app_cache_version = version
        self._app_cache_data = data
        return data

    @staticmethod
    def _read_app(conn):
        """The `app` row; from identityVersion 3 its chats come from the `chats` table."""
        row = conn.execute("SELECT value FROM state WHERE key = 'app'").fetchone()
        if row is None:
            raise StoreError("missing", "metadata.sqlite has no 'app' state")
        data = _load_json_blob(row["value"], "'app'")
        version = data.get("identityVersion")
        if isinstance(version, (int, float)) and version > MAX_IDENTITY_VERSION:
            raise StoreError("unsupported_version", f"metadata.sqlite has identityVersion {version}; this build reads up to {MAX_IDENTITY_VERSION}")
        if version == 3:
            rows = conn.execute("SELECT payload FROM chats ORDER BY insertion_seq ASC").fetchall()
            data["chats"] = [_load_json_blob(chat["payload"], "chat") for chat in rows]
        return data

    def state_value(self, key, root=None):
        """The decoded value, or None when it is missing or unreadable; a format of a newer app raises `StoreError`."""
        if key == "app":
            try:
                return self.load_app_state(root)
            except StoreError as exc:
                if exc.code in UNSUPPORTED_CODES:
                    raise
                return None
        try:
            db_path = self.metadata_path(root)
            conn = self.connect_ro(db_path, label="metadata.sqlite")
            row = conn.execute("SELECT value FROM state WHERE key = ?", [key]).fetchone()
        except (StoreError, sqlite3.Error):
            return None
        if row is None:
            return None
        try:
            return json.loads(decode_state_blob(row["value"]))
        except ValueError:
            return None


def project_in_scope(ctx, project_id):
    """False for a record of another project, or without a project, when `ctx` is limited to one."""
    scope = ctx.project_scope_id if ctx is not None else None
    return scope is None or isinstance(project_id, str) and project_id.lower() == scope


def chat_in_scope(ctx, chat_id, project_id=None):
    """`project_in_scope` for a chat; an unknown project comes from the app's own record, then from the chat index."""
    if ctx is None or ctx.project_scope_id is None:
        return True
    return project_in_scope(ctx, project_id or _stored_project_id(ctx, chat_id))


def _stored_project_id(ctx, chat_id):
    if not isinstance(chat_id, str) or not chat_id:
        return None
    if ctx.root:
        for chat in (ctx.state_value("app") or {}).get("chats", []):
            if chat.get("id") == chat_id:
                return chat.get("projectID")
    if ctx.index:
        try:
            row = ctx.connect_ro(ctx.index, label="chat-index.sqlite").execute("SELECT project_id FROM chats WHERE id = ?", [chat_id]).fetchone()
        except (StoreError, sqlite3.Error):
            return None
        return row["project_id"] if row is not None else None
    return None


def short(text, limit=TEXT_LIMIT):
    text = " ".join(str(text or "").split())
    return text if len(text) <= limit else text[:limit] + "…"


def message_entry(base, text, limit):
    cleaned = str(text or "").strip()
    if len(cleaned) > limit:
        return {**base, "text": cleaned[:limit] + "…", "truncated": True, "total_chars": len(cleaned)}
    return {**base, "text": cleaned}


def detail_entry(base, value, limit=TEXT_LIMIT):
    """Event entry for anything but a chat message: one line at the default limit, original formatting above it."""
    raw = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False) if value else ""
    raw = raw.strip()
    entry = message_entry(base, " ".join(raw.split()) if limit <= TEXT_LIMIT else raw, limit)
    if entry.get("truncated"):
        entry["total_chars"] = len(raw)
    return entry


def local_iso(value, reference=False):
    """ISO time in the Mac's time zone from Unix seconds, app seconds (since 2001) or an ISO string."""
    try:
        if isinstance(value, str):
            moment = datetime.fromisoformat(value.replace("Z", "+00:00"))
        else:
            moment = datetime.fromtimestamp(value + (REFERENCE_DATE if reference else 0), timezone.utc)
        return moment.astimezone().isoformat(timespec="seconds")
    except (TypeError, ValueError, OverflowError, OSError):
        return None


local = local_iso


def age(snapshot):
    try:
        generated = datetime.fromisoformat(snapshot["generatedAt"].replace("Z", "+00:00"))
        return int((datetime.now(timezone.utc) - generated).total_seconds())
    except (KeyError, ValueError, AttributeError):
        return None


def day(value, end=False):
    if not value:
        return None
    try:
        date = datetime.strptime(value, "%Y-%m-%d") + (timedelta(days=1) if end else timedelta())
    except ValueError:
        raise ValueError("Dates must look like 2026-10-29")
    return date.timestamp()  # Local midnight.


def stamp(value):
    return datetime.fromtimestamp(value).isoformat(timespec="minutes") if value else None


def normalize_chat_id(value):
    text = str(value or "").strip()
    if text.lower().startswith("switchboard-chat:"):
        text = text.split(":", 1)[1].strip()
    return text


def escape_like(text):
    """Escape SQLite LIKE metacharacters for use with `ESCAPE '\\'`."""
    return str(text or "").replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def normalize_agent_index(raw):
    """Normalize agent filter aliases to chat-index.sqlite `chats.agent` values."""
    cleaned = str(raw or "").strip()
    if not cleaned:
        return None
    return AGENT_INDEX_ALIASES.get(cleaned.lower(), cleaned)


def normalize_agent_id(raw):
    """Normalize agent aliases to canonical connection/ledger agent IDs."""
    cleaned = str(raw or "").strip()
    if not cleaned:
        return None
    return AGENT_CANONICAL_ALIASES.get(cleaned.lower(), cleaned.lower())


def utf8_json_bytes(payload):
    return len(json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8"))


def effective_budget(max_bytes, requested_chars=None):
    """Unified response byte budget: None when disabled; explicit char requests raise ceiling up to 220 KB."""
    if max_bytes is None:
        return None
    limit = max(512, int(max_bytes))
    if requested_chars is not None:
        return min(MAX_OVERRIDE_OBSERVATION_BYTES, max(limit, int(requested_chars) * 4 + 2048))
    return limit


def truncate_utf8_str(text, max_bytes, suffix="…"):
    """Truncate a string so its UTF-8 encoding (including suffix) fits within max_bytes without splitting codepoints."""
    encoded = text.encode("utf-8")
    if len(encoded) <= max_bytes:
        return text
    suffix_bytes = suffix.encode("utf-8")
    if max_bytes <= len(suffix_bytes):
        return ""
    target = max_bytes - len(suffix_bytes)
    lo, hi = 0, len(text)
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if len(text[:mid].encode("utf-8")) <= target:
            lo = mid
        else:
            hi = mid - 1
    return text[:lo] + suffix


def _find_longest_trimmable_string(obj, preferred_keys, min_bytes=24):
    """Return (container, key_or_index, byte_len, is_preferred) for the longest trimmable string."""
    best = None

    def walk(node):
        nonlocal best
        if isinstance(node, dict):
            for k, v in node.items():
                if k in PROTECTED_ID_KEYS or k in HINT_KEYS:
                    continue
                if isinstance(v, str):
                    blen = len(v.encode("utf-8"))
                    if blen > min_bytes:
                        pref = 1 if k in preferred_keys else 0
                        score = (pref, blen)
                        if best is None or score > best[0]:
                            best = (score, node, k, blen)
                elif isinstance(v, (dict, list)):
                    walk(v)
        elif isinstance(node, list):
            for idx, v in enumerate(node):
                if isinstance(v, str):
                    blen = len(v.encode("utf-8"))
                    if blen > min_bytes:
                        score = (0, blen)
                        if best is None or score > best[0]:
                            best = (score, node, idx, blen)
                elif isinstance(v, (dict, list)):
                    walk(v)

    walk(obj)
    if best is None:
        return None
    return best[1], best[2], best[3]


def shape_utf8_budget(
    result,
    max_bytes,
    list_key=None,
    drop_from="end",
    secondary_lists=(),
    text_fields=("text", "prompt", "output", "target", "first_request", "summary", "snippet"),
    on_drop=None,
    trim_secondary_first=False,
    hint=None,
):
    """Shape a JSON-serializable response dict to fit within max_bytes UTF-8 bytes.

    Guarantees:
    - No-op when max_bytes is None or payload already fits.
    - Never drops a non-empty primary list down to 0 items; instead shrinks text fields and sets `truncated: True`.
    - Never truncates protected identifier keys (`id`, `chat_id`, `project_id`, etc.).
    - `trim_secondary_first` empties `secondary_lists` before any item of the primary list is dropped.
    - Every item cut from a secondary list is counted in `omitted_<list>`; `hint` tells the caller how to read the rest.
    """
    if max_bytes is None or utf8_json_bytes(result) <= max_bytes:
        return result
    if hint:
        result["truncation_hint"] = hint

    def trim_secondary():
        for sec_key, sec_drop_from in secondary_lists:
            sec = result.get(sec_key)
            if not isinstance(sec, list):
                continue
            while sec and utf8_json_bytes(result) > max_bytes:
                sec.pop(0 if sec_drop_from == "front" else -1)
                result["omitted_" + sec_key] = result.get("omitted_" + sec_key, 0) + 1
                result["truncated"] = True

    if trim_secondary_first:
        trim_secondary()
    dropped_count = 0
    if list_key and isinstance(result.get(list_key), list):
        items = result[list_key]
        while len(items) > 1 and utf8_json_bytes(result) > max_bytes:
            drop = max(1, len(items) // 4) if len(items) > 16 else 1
            drop = min(drop, len(items) - 1)
            if drop_from == "front":
                del items[:drop]
            else:
                del items[-drop:]
            dropped_count += drop
            result["truncated"] = True
        if dropped_count > 0 and on_drop is not None:
            on_drop(result, dropped_count)

    # Trim optional secondary lists (e.g. app_events, turns) before cutting the kept primary item's text.
    trim_secondary()

    preferred = frozenset(text_fields)
    for _ in range(64):
        current = utf8_json_bytes(result)
        if current <= max_bytes:
            break
        excess = current - max_bytes
        found = _find_longest_trimmable_string(result, preferred, min_bytes=20)
        if found is None:
            found = _find_longest_trimmable_string(result, preferred, min_bytes=8)
        if found is None:
            break
        container, key, blen = found
        # Leave small headroom for the added `"truncated":true` field and ellipsis.
        target = max(12, blen - excess - 48)
        if target >= blen:
            target = max(8, blen // 2)
        original = container[key]
        shortened = truncate_utf8_str(original, target)
        if shortened == original:
            break
        container[key] = shortened
        if isinstance(container, dict) and key in preferred:
            container["truncated"] = True
            container.setdefault("total_chars", len(original))
        result["truncated"] = True

    return result


def as_of_now():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def redact_text(text):
    value = str(text)
    for pattern, replacement in REDACTIONS:
        value = pattern.sub(replacement, value)
    return value


def strip_url_userinfo(url):
    """Strip any user:password@ from a URL while preserving scheme, host, port, and path."""
    if not isinstance(url, str):
        return None
    cleaned = url.strip()
    if not cleaned:
        return None
    try:
        parts = urlsplit(cleaned)
        if not parts.scheme or not parts.netloc:
            return redact_text(cleaned)
        host = parts.hostname or ""
        if ":" in host and not host.startswith("["):
            host = f"[{host}]"
        netloc = f"{host}:{parts.port}" if parts.port is not None else host
        rebuilt = urlunsplit((parts.scheme, netloc, parts.path, parts.query, parts.fragment))
        return redact_text(rebuilt)
    except ValueError:
        return redact_text(cleaned)


def is_valid_protected_id(value):
    if not isinstance(value, str):
        return False
    if not SAFE_ID_RE.fullmatch(value):
        return False
    if any(tok in value for tok in ("@", "://", "=", "?")):
        return False
    return True


def sanitize_output(obj, max_str_chars=24000, _key=None):
    """Unified output sanitizer: format-validates protected IDs without regex redaction,
    and applies best-effort redact() + length limits to every other string."""
    if obj is None or isinstance(obj, (bool, int, float)):
        return obj
    if isinstance(obj, str):
        if _key in PROTECTED_ID_KEYS and is_valid_protected_id(obj):
            return obj
        redacted = redact_text(obj)
        limit = 200 if _key in PROTECTED_ID_KEYS else max_str_chars
        if len(redacted) > limit:
            return redacted[:limit] + "…"
        return redacted
    if isinstance(obj, list):
        return [sanitize_output(item, max_str_chars=max_str_chars) for item in obj]
    if isinstance(obj, dict):
        return {
            str(k): sanitize_output(v, max_str_chars=max_str_chars, _key=str(k))
            for k, v in obj.items()
        }
    return redact_text(str(obj))[:max_str_chars]


def parse_timestamp_bound(raw, end=False):
    """Parse YYYY-MM-DD (local day; end=True -> next local midnight exclusive) or ISO-8601 datetime."""
    if raw is None:
        return None, False
    if not isinstance(raw, str) or not raw.strip():
        raise ValueError("Time bound must be a YYYY-MM-DD date or ISO-8601 datetime")
    text = raw.strip()
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
        try:
            dt = datetime.strptime(text, "%Y-%m-%d") + (timedelta(days=1) if end else timedelta())
        except ValueError:
            raise ValueError("Invalid date; use YYYY-MM-DD")
        return dt.timestamp(), True
    iso_text = text.replace("Z", "+00:00").replace(" ", "T")
    try:
        dt = datetime.fromisoformat(iso_text)
    except ValueError:
        raise ValueError("Invalid timestamp; use YYYY-MM-DD or ISO-8601")
    if dt.tzinfo is None:
        return dt.timestamp(), False
    return dt.timestamp(), False


def parse_window(since_raw, until_raw):
    since_ts, _ = parse_timestamp_bound(since_raw, end=False)
    until_ts, _ = parse_timestamp_bound(until_raw, end=True)
    if since_ts is not None and until_ts is not None and since_ts >= until_ts:
        raise ValueError("since must be earlier than until")
    return since_ts, until_ts


def load_json_file(path, label="file", max_bytes=32 * 1024 * 1024):
    """Read a JSON file with typed StoreError classification (missing vs permission_denied vs corrupt)."""
    raw = str(path)
    try:
        st = os.stat(raw)
    except OSError as exc:
        raise classify_os_error(exc, label) from None
    if st.st_size > max_bytes:
        raise StoreError("corrupt", f"{label} exceeds maximum supported size")
    try:
        with open(raw, encoding="utf-8") as handle:
            data = json.load(handle)
    except OSError as exc:
        raise classify_os_error(exc, label) from None
    except (ValueError, UnicodeDecodeError) as exc:
        raise StoreError("corrupt", f"Corrupt JSON in {label}: {exc}") from None
    if not isinstance(data, dict):
        raise StoreError("corrupt", f"Unexpected JSON root in {label}")
    return data


def build_role_catalog(app):
    """Build role lookup dict mirroring Swift `AgentRoleCatalog` (`AgentRoles.swift:100-147`)."""
    catalog = dict(ROLE_PRESETS)
    roles_obj = app.get("roles") if isinstance(app, dict) else None
    custom_list = roles_obj.get("custom") if isinstance(roles_obj, dict) else None
    if isinstance(custom_list, list):
        for entry in custom_list:
            if not isinstance(entry, dict):
                continue
            rid = entry.get("id")
            if not isinstance(rid, str) or not rid or rid in ROLE_PRESETS:
                continue
            catalog[rid] = {
                "id": rid,
                "titleRU": str(entry.get("titleRU") or rid),
                "titleEN": str(entry.get("titleEN") or rid),
                "rank": len(ROLE_ORDER),
                "builtin": False,
            }
    return catalog


def legacy_role_id(access_mode):
    return "operator" if access_mode == "fullAccess" else "editor"


def project_chat_role(project, catalog):
    if isinstance(project, dict):
        role = catalog.get(project.get("chatRoleID"))
        if role is not None:
            return role
        return ROLE_PRESETS[legacy_role_id(project.get("defaultChatAccessMode") or "standard")]
    return ROLE_PRESETS["editor"]


def project_job_role(project, catalog):
    if isinstance(project, dict):
        role = catalog.get(project.get("jobRoleID"))
        if role is not None:
            return role
        return ROLE_PRESETS[legacy_role_id(project.get("accessMode") or "standard")]
    return ROLE_PRESETS["editor"]


def chat_resolved_role(chat, project, catalog):
    """Mirror `Chat.resolvedRole(in:catalog:)` (`AgentRoles.swift:165-169`). Returns (role_dict, source)."""
    if isinstance(chat, dict):
        explicit = catalog.get(chat.get("roleID"))
        if explicit is not None:
            return explicit, "explicit"
        if chat.get("inheritsProjectAccess") is True and isinstance(project, dict):
            return project_chat_role(project, catalog), "inherited"
        return ROLE_PRESETS[legacy_role_id(chat.get("accessMode") or "standard")], "legacy"
    return ROLE_PRESETS["editor"], "legacy"


def chat_resolved_add_ons(chat, project):
    """Mirror `Chat.resolvedAddOns(in:)` (`AgentRoles.swift:171`)."""
    raw = None
    if isinstance(chat, dict) and chat.get("roleAddOns") is not None:
        raw = chat.get("roleAddOns")
    elif isinstance(project, dict) and project.get("chatRoleAddOns") is not None:
        raw = project.get("chatRoleAddOns")
    if not isinstance(raw, list):
        return []
    seen = {item for item in raw if isinstance(item, str) and item in VALID_ADD_ONS}
    return [item for item in VALID_ADD_ONS if item in seen]


def job_resolved_role(job, project, catalog):
    """Mirror `ManagedJob.role(project:catalog:)` (`ScheduledExecution.swift:6-10`, rank clamp).

    Returns `(effective_role, clamped_bool)`.
    """
    proj_role = project_job_role(project, catalog)
    own_id = job.get("roleID") if isinstance(job, dict) else None
    own = catalog.get(own_id) if isinstance(own_id, str) else None
    if own is not None and own["rank"] <= proj_role["rank"]:
        return own, False
    clamped = own is not None and own["rank"] > proj_role["rank"]
    return proj_role, clamped


def is_path_query(query):
    return query.startswith(("/", "~"))


def _project_pool(projects, include_removed):
    return [p for p in projects if isinstance(p, dict) and (include_removed or not p.get("removed")) and p.get("id") and p.get("name")]


def match_projects(projects, query, include_removed=False):
    """Projects of the first tier that matches: UUID, canonical path, exact name, folder name (case-insensitive except paths).

    More than one result means the query is ambiguous. `handoff.py` keeps its own copy of this order.
    """
    needle = query.strip()
    needle_low = needle.lower()
    pool = _project_pool(projects, include_removed)
    path = os.path.realpath(os.path.expanduser(needle)) if is_path_query(needle) else None
    tiers = (
        lambda p: str(p["id"]).lower() == needle_low,
        lambda p: path is not None and bool(p.get("path")) and os.path.realpath(str(p["path"])) == path,
        lambda p: str(p["name"]).lower() == needle_low,
        lambda p: os.path.basename(str(p.get("path") or "").rstrip("/")).lower() == needle_low,
    )
    for matches in tiers:
        found = [p for p in pool if matches(p)]
        if found:
            return found
    return []


def find_project(projects, query, include_removed=False):
    """Lookup by `match_projects`, then by unique name substring; an ambiguous query fails with a candidate list."""
    if not isinstance(query, str) or not query.strip():
        raise ValueError("Project query must be a non-empty string")
    needle = query.strip()
    needle_low = needle.lower()
    pool = _project_pool(projects, include_removed)
    exact = match_projects(pool, needle, include_removed=True)
    if len(exact) == 1:
        return exact[0]
    if len(exact) > 1:
        cands = ", ".join(f"{p['name']} ({p['id']})" for p in exact[:10])
        raise ValueError(f"Ambiguous project '{needle}'; pass a project ID. Candidates: {cands}")
    by_sub = [] if is_path_query(needle) else [p for p in pool if needle_low in str(p["name"]).lower()]
    if len(by_sub) == 1:
        return by_sub[0]
    if len(by_sub) > 1:
        cands = ", ".join(f"{p['name']} ({p['id']})" for p in by_sub[:10])
        raise ValueError(f"Ambiguous project '{needle}'; pass a project ID. Candidates: {cands}")
    available = ", ".join(str(p["name"]) for p in pool[:15]) or "(none)"
    raise ValueError(f"Unknown project '{needle}'. Available: {available}")


def find_job(jobs, query):
    """Case-insensitive job lookup by UUID, exact name, or unique name substring with candidate list on ambiguity."""
    if not isinstance(query, str) or not query.strip():
        raise ValueError("Job id or name is required")
    needle = query.strip()
    needle_low = needle.lower()
    pool = [j for j in jobs if isinstance(j, dict) and j.get("id")]
    by_id = [j for j in pool if str(j["id"]).lower() == needle_low]
    if len(by_id) == 1:
        return by_id[0]
    by_exact = [j for j in pool if str(j.get("name") or "").lower() == needle_low]
    if len(by_exact) == 1:
        return by_exact[0]
    if len(by_exact) > 1:
        cands = ", ".join(f"{j.get('name')} ({j['id']})" for j in by_exact[:10])
        raise ValueError(f"Ambiguous job '{needle}'; pass a job UUID. Candidates: {cands}")
    by_sub = [j for j in pool if needle_low in str(j.get("name") or "").lower()]
    if len(by_sub) == 1:
        return by_sub[0]
    if len(by_sub) > 1:
        cands = ", ".join(f"{j.get('name')} ({j['id']})" for j in by_sub[:10])
        raise ValueError(f"Ambiguous job '{needle}'; pass a job UUID. Candidates: {cands}")
    available = ", ".join(f"{j.get('name')} ({j['id']})" for j in pool[:10]) or "(none)"
    raise ValueError(f"Unknown scheduled job '{needle}'. Available: {available}")
