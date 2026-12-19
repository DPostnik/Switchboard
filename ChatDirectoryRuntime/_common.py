"""Shared read-only runtime context, SQLite connection cache, and helpers for ChatDirectoryRuntime.

Standard library only (Python 3.9+). Never mutates sys.path or writes bytecode.
"""
import sys

sys.dont_write_bytecode = True

import errno
import json
import os
import re
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path

UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
REFERENCE_DATE = 978307200  # Seconds from 1970 to 2001-01-01, the epoch of the app's stored dates.
TEXT_LIMIT = 400
MESSAGE_LIMIT = 4000
MAX_MESSAGE_LIMIT = 50000
MAX_OVERRIDE_OBSERVATION_BYTES = 220_000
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
        super().__init__(message)


def classify_os_error(exc, label="store"):
    if isinstance(exc, FileNotFoundError) or getattr(exc, "errno", None) == errno.ENOENT:
        return StoreError("missing", f"{label} not found / Файл {label} не найден")
    if isinstance(exc, PermissionError) or getattr(exc, "errno", None) in (errno.EACCES, errno.EPERM):
        return StoreError("permission_denied", f"Permission denied reading {label} / Нет прав на чтение {label}")
    return StoreError("corrupt", f"Could not read {label}: {exc} / Ошибка чтения {label}: {exc}")


def classify_sqlite_error(exc, path, label="database"):
    text = str(exc).lower()
    if "locked" in text or "busy" in text:
        return StoreError("busy", f"{label} is temporarily busy / База {label} временно занята")
    if "not a database" in text or "malformed" in text or "corrupt" in text or "file is encrypted" in text:
        return StoreError("corrupt", f"{label} is corrupted / База {label} повреждена")
    if "unable to open" in text:
        try:
            st = os.stat(path)
            if not os.access(path, os.R_OK):
                return StoreError("permission_denied", f"Permission denied reading {label} / Нет прав на чтение {label}")
            if st.st_size == 0:
                return StoreError("corrupt", f"{label} is empty or corrupted / База {label} пуста или повреждена")
        except OSError as os_exc:
            return classify_os_error(os_exc, label)
        return StoreError("permission_denied", f"Unable to open {label} / Не удалось открыть {label}")
    if "no such table" in text:
        return StoreError("corrupt", f"{label} schema is missing expected table / В базе {label} отсутствует таблица")
    return StoreError("corrupt", f"{label} error: {exc} / Ошибка базы {label}: {exc}")


class RuntimeContext:
    """Long-lived read-only SQLite connection cache and data_version-validated state['app'] cache."""

    def __init__(self, root=None, index=None, max_observation_bytes=None, app_state=False):
        self.root = str(root) if root else None
        self.index = str(index) if index else None
        self.max_observation_bytes = max_observation_bytes
        self.app_state = bool(app_state)
        self._conns = {}  # resolved_path -> (sqlite3.Connection, (st_dev, st_ino))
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

        identity = (st.st_dev, st.st_ino)
        cached = self._conns.get(resolved)
        if cached is not None:
            conn, cached_id = cached
            if cached_id == identity:
                return conn
            self.drop_connection(resolved)

        if not os.access(resolved, os.R_OK):
            raise StoreError("permission_denied", f"Permission denied reading {label} / Нет прав на чтение {label}")

        uri = Path(resolved).as_uri() + "?mode=ro"
        try:
            conn = sqlite3.connect(uri, uri=True, timeout=5.0)
            conn.row_factory = sqlite3.Row
            conn.execute("PRAGMA query_only = ON")
            conn.execute("PRAGMA busy_timeout = 5000")
        except sqlite3.Error as exc:
            raise classify_sqlite_error(exc, resolved, label) from None

        self._conns[resolved] = (conn, identity)
        return conn

    def drop_connection(self, path):
        if not path:
            return
        resolved = os.path.realpath(str(path))
        entry = self._conns.pop(resolved, None)
        if entry is not None:
            conn, _ = entry
            if self._app_cache_conn is conn:
                self._app_cache_conn = None
                self._app_cache_version = None
                self._app_cache_data = None
            try:
                conn.close()
            except sqlite3.Error:
                pass

    def close(self):
        for conn, _ in list(self._conns.values()):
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
            raise StoreError("missing", "Data root is not configured / Каталог данных не задан")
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
            row = conn.execute("SELECT value FROM state WHERE key = 'app'").fetchone()
        except sqlite3.Error as exc:
            self.drop_connection(db_path)
            raise classify_sqlite_error(exc, db_path, label="metadata.sqlite") from None

        if row is None:
            raise StoreError("missing", "metadata.sqlite has no 'app' state / В metadata.sqlite нет записи 'app'")
        try:
            data = json.loads(row["value"])
        except (ValueError, TypeError) as exc:
            raise StoreError("corrupt", f"Corrupt 'app' JSON in metadata.sqlite: {exc} / Повреждённый JSON 'app' в metadata.sqlite") from None
        if not isinstance(data, dict):
            raise StoreError("corrupt", "Invalid 'app' state shape in metadata.sqlite / Некорректная структура 'app' в metadata.sqlite")
        self._app_cache_conn = conn
        self._app_cache_version = version
        self._app_cache_data = data
        return data

    def state_value(self, key, root=None):
        if key == "app":
            try:
                return self.load_app_state(root)
            except StoreError:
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
            return json.loads(row["value"])
        except (ValueError, TypeError):
            return None


def short(text, limit=TEXT_LIMIT):
    text = " ".join(str(text or "").split())
    return text if len(text) <= limit else text[:limit] + "…"


def message_entry(base, text, limit):
    cleaned = str(text or "").strip()
    if len(cleaned) > limit:
        return {**base, "text": cleaned[:limit] + "…", "truncated": True, "total_chars": len(cleaned)}
    return {**base, "text": cleaned}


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
                if k in PROTECTED_ID_KEYS:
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
):
    """Shape a JSON-serializable response dict to fit within max_bytes UTF-8 bytes.

    Guarantees:
    - No-op when max_bytes is None or payload already fits.
    - Never drops a non-empty primary list down to 0 items; instead shrinks text fields and sets `truncated: True`.
    - Never truncates protected identifier keys (`id`, `chat_id`, `project_id`, etc.).
    """
    if max_bytes is None or utf8_json_bytes(result) <= max_bytes:
        return result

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

    # Trim optional secondary lists (e.g. app_events, turns, recent_runs) before cutting the kept primary item's text.
    for sec_key, sec_drop_from in secondary_lists:
        sec = result.get(sec_key)
        if not isinstance(sec, list):
            continue
        while sec and utf8_json_bytes(result) > max_bytes:
            if sec_drop_from == "front":
                sec.pop(0)
            else:
                sec.pop()
            result["truncated"] = True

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
