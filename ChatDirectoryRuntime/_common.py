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
STATES = ["needs-approval", "needs-answer", "failed", "unread", "working", "idle"]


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
