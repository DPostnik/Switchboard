"""App-owned project backlog tools (`list_backlog`, `add_backlog_item`, `update_backlog_item`, `close_backlog_item`).

Sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
Reuses text sanitization and file locking helpers from `handoff.py`; loads `_common.py` only to apply a byte budget
and to resolve an explicit `project`.

The only writer of backlog files: the app itself runs `backlog.py --host-update` for a decision of the user and `--host-close`
for work that it published. Who made a decision is known only to the app, which keeps it in its own ledger; this module
sees Markdown and inbox notes.
"""
import sys

sys.dont_write_bytecode = True

import argparse
import contextlib
import hashlib
import importlib.util
import json
import os
import re
import stat
import tempfile
import uuid
from datetime import datetime
from pathlib import Path


def _sibling(name):
    key = f"_swb_chatdir_{name}"
    existing = sys.modules.get(key)
    if existing is not None:
        return existing
    mod_path = os.path.join(os.path.dirname(os.path.realpath(__file__)), f"{name}.py")
    spec = importlib.util.spec_from_file_location(key, mod_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Runtime module {name}.py is unavailable")
    module = importlib.util.module_from_spec(spec)
    sys.modules[key] = module
    try:
        spec.loader.exec_module(module)
    except Exception as exc:
        sys.modules.pop(key, None)
        raise RuntimeError(f"Failed to load {name}.py: {exc}") from None
    return module


def _handoff():
    return _sibling("handoff")


def _sanitize_single_line(raw, max_bytes, field_name):
    return _handoff()._sanitize_single_line(raw, max_bytes, field_name)


def _sanitize_multi_line(raw, max_bytes, field_name, required=True):
    return _handoff()._sanitize_multi_line(raw, max_bytes, field_name, required=required)


def _exclusive_file_lock(lock_path):
    return _handoff()._exclusive_file_lock(lock_path)


# A registered project may be named by its folder path; a plain section name stays within 120 bytes.
BACKLOG_MAX_PROJECT_BYTES = 1024
UUID_RE = re.compile(r"[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")
BACKLOG_LOCAL_CANDIDATES = (
    "BACKLOG.md", "backlog.md", "docs/backlog.md", "docs/BACKLOG.md",
    "TODO.md", "todo.md", "docs/TODO.md", "docs/todo.md",
)
BACKLOG_MAX_FILE_BYTES = 512 * 1024
BACKLOG_MAX_TITLE_BYTES = 240
BACKLOG_MAX_DETAILS_BYTES = 4000
BACKLOG_MAX_NOTES = 40
BACKLOG_MAX_QUERY_BYTES = 2000
BACKLOG_EXCERPT_CHARS = 120
BACKLOG_NOTE_EXCERPT_CHARS = 400
BACKLOG_CHECKBOX_RE = re.compile(r"^(\s*[-*]\s+)\[([ xX])\]\s+(.+)$")
BACKLOG_HEADING_RE = re.compile(r"^(#{2,3})\s+(.+?)\s*$")
BACKLOG_ADDED_RE = re.compile(r"_\((?:добавлено|added)\s+(\d{4}-\d{2}-\d{2})\)_", re.IGNORECASE)
BACKLOG_BOLD_RE = re.compile(r"^\*\*(.+?)\*\*(.*)$")
BACKLOG_OPEN_STATUSES = ("raw", "needs_decision", "waiting_external", "ready", "deferred")
# Tags match ASCII letters only, so the app can repeat the hashes below byte for byte (`AutonomyBacklogKey`).
BACKLOG_STATUS_TAG_RE = re.compile(r"\[(" + "|".join(BACKLOG_OPEN_STATUSES) + r")\]", re.IGNORECASE | re.ASCII)
BACKLOG_EFFORT_TAG_RE = re.compile(r"\[(light|heavy)\]", re.IGNORECASE | re.ASCII)
BACKLOG_ANY_TAG_RE = re.compile(r"\[(" + "|".join(BACKLOG_OPEN_STATUSES + ("light", "heavy")) + r")\]", re.IGNORECASE | re.ASCII)
BACKLOG_HASH_RE = re.compile(r"[0-9a-f]{64}")
BACKLOG_NOTE_TARGET_RE = re.compile(r"^(?:закрыть|добавить|обновить|close|add|update)\b[^:]*`[^`]*`[^:]*:\s*(.+)$", re.IGNORECASE)
BACKLOG_NOTE_SECTION_RE = re.compile(r"`###\s+([^`]+)`")
BACKLOG_WIKILINK_RE = re.compile(r"\[\[(?:projects/)?([^\]|]+)(?:\|[^\]]+)?\]\]")
CYRILLIC_TRANSLIT = {
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "zh", "з": "z", "и": "i",
    "й": "y", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t",
    "у": "u", "ф": "f", "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sch", "ъ": "", "ы": "y", "ь": "",
    "э": "e", "ю": "yu", "я": "ya",
}


class BacklogUpdateError(ValueError):
    """A refused update; `code` lets the app show its own localized text."""
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def _fold(text):
    return " ".join((text or "").split()).lower()


def _length_prefixed_hash(parts):
    digest = hashlib.sha256()
    for part in parts:
        encoded = part.encode("utf-8")
        digest.update(f"{len(encoded)}:".encode("ascii") + encoded)
    return digest.hexdigest()


def _strip_status_tags(text):
    return BACKLOG_STATUS_TAG_RE.sub(" ", text or "")


def compute_item_key(project_id, source, section, title):
    """Identity of an item: stable while its project, source, section and title stay."""
    return _length_prefixed_hash([project_id.strip().lower(), source.strip().lower(), _fold(section), _fold(title)])


def compute_content_hash(title, details):
    """What a decision was made about. A change of the status alone keeps it."""
    return _length_prefixed_hash([_fold(_strip_status_tags(title)), _fold(_strip_status_tags(details))])


def backlog_read_available(options):
    return bool(getattr(options, "backlog_project", None))


def backlog_write_available(options):
    return backlog_read_available(options) and bool(getattr(options, "backlog_allow_writes", False))


def _backlog_normalize_key(raw):
    text = (raw or "").strip().lower()
    text = re.sub(r"[\s_]+", "-", text)
    return re.sub(r"[^a-z0-9а-яё.-]+", "", text).strip("-")


def _backlog_slug(text, max_len=48):
    out = []
    for ch in (text or "").lower():
        if ch in CYRILLIC_TRANSLIT:
            out.append(CYRILLIC_TRANSLIT[ch])
        elif ("a" <= ch <= "z") or ("0" <= ch <= "9"):
            out.append(ch)
        else:
            out.append("-")
    slug = re.sub(r"-+", "-", "".join(out)).strip("-")[:max_len].strip("-")
    return slug or hashlib.sha256((text or "item").encode("utf-8")).hexdigest()[:10]


def _backlog_safe_child(root_dir, rel_path, allow_missing=False):
    if not isinstance(rel_path, str):
        raise ValueError("Invalid relative path")
    cleaned = rel_path.strip()
    if not cleaned or cleaned.startswith("/") or cleaned.startswith("~") or "\\" in cleaned or "\x00" in cleaned:
        raise ValueError("Invalid relative path")
    parts = cleaned.split("/")
    for part in parts:
        if not part or part in (".", "..", ".git") or part.startswith(".env"):
            raise ValueError("Forbidden path segment")
    root_real = Path(os.path.realpath(root_dir))
    cursor = root_real
    for part in parts:
        cursor = cursor / part
        if cursor.is_symlink():
            raise ValueError("Symlinked backlog paths are refused")
    resolved = Path(os.path.realpath(cursor))
    if resolved != root_real and root_real not in resolved.parents:
        raise ValueError("Path escapes allowed root")
    if not allow_missing and not cursor.exists():
        return None
    return cursor


def _backlog_lock_path(target_path):
    digest = hashlib.sha256(os.path.realpath(target_path).encode("utf-8")).hexdigest()[:20]
    return Path(tempfile.gettempdir()) / f"switchboard-backlog-{digest}.lock"


def _atomic_write_text(target_path, content):
    encoded = content.encode("utf-8")
    if len(encoded) > BACKLOG_MAX_FILE_BYTES:
        raise ValueError("Backlog file exceeds 512 KiB size limit")
    mode = 0o644
    try:
        mode = stat.S_IMODE(os.stat(target_path).st_mode)
    except FileNotFoundError:
        pass
    temp_path = target_path.parent / f".{target_path.name}.{uuid.uuid4().hex[:8]}.tmp"
    descriptor = os.open(temp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(encoded)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_path, target_path)
    except OSError:
        with contextlib.suppress(OSError):
            os.unlink(temp_path)
        raise


def _read_text_bounded(path_obj):
    if path_obj.is_symlink() or not path_obj.is_file():
        return None
    size = path_obj.stat().st_size
    if size > BACKLOG_MAX_FILE_BYTES:
        raise ValueError(f"Backlog file too large ({size} bytes)")
    # Bytes, so an update keeps the line endings of the file.
    return path_obj.read_bytes().decode("utf-8", errors="replace")


def _section_aliases(raw_heading):
    aliases = set()
    cleaned = raw_heading.strip()
    primary = re.split(r"\s*[\(\[]", cleaned, maxsplit=1)[0].strip()
    if primary:
        aliases.add(_backlog_normalize_key(primary))
    aliases.add(_backlog_normalize_key(cleaned))
    for match in BACKLOG_WIKILINK_RE.finditer(cleaned):
        aliases.add(_backlog_normalize_key(match.group(1)))
    return {a for a in aliases if a}


def _strip_tags(text):
    return re.sub(r"\s*" + BACKLOG_ANY_TAG_RE.pattern + r"\s*", " ", text, flags=re.IGNORECASE | re.ASCII).strip()


def _status_tag(body):
    """The tag that gives an item its status: the first one after a bold title, else the first one of the line."""
    bold = BACKLOG_BOLD_RE.match(body)
    return (BACKLOG_STATUS_TAG_RE.search(body, bold.start(2)) if bold else None) or BACKLOG_STATUS_TAG_RE.search(body)


def _mark_duplicate_titles(items):
    """`items` come from one file. Their updates are refused, so the reader must see why."""
    counts = {}
    for item in items:
        if not item["checked"]:
            key = (_fold(item["section"]), _fold(item["title"]))
            counts.setdefault(key, []).append(item)
    for same in counts.values():
        if len(same) > 1:
            for item in same:
                item["duplicate_title"] = True


def _parse_backlog_markdown(text):
    items = []
    sections = []
    seen_sections = set()
    current_h2 = None
    current_h3 = None
    current_aliases = set()

    for line_no, line in enumerate(text.splitlines(), start=1):
        heading = BACKLOG_HEADING_RE.match(line)
        if heading:
            level, title = len(heading.group(1)), heading.group(2).strip()
            if level == 2:
                current_h2 = title
                current_h3 = None
                current_aliases = _section_aliases(title)
            else:
                current_h3 = title
                current_aliases = _section_aliases(title)
            sec_label = re.split(r"\s*[\(\[]", title, maxsplit=1)[0].strip() or title
            if sec_label not in seen_sections:
                seen_sections.add(sec_label)
                sections.append({"heading": title, "name": sec_label, "aliases": sorted(current_aliases), "level": level, "line": line_no})
            continue

        cb = BACKLOG_CHECKBOX_RE.match(line)
        if not cb:
            continue
        checked = cb.group(2).lower() == "x"
        body = cb.group(3).strip()

        added_match = BACKLOG_ADDED_RE.search(body)
        added = added_match.group(1) if added_match else None
        body_wo_added = BACKLOG_ADDED_RE.sub("", body).strip()

        bold = BACKLOG_BOLD_RE.match(body_wo_added)
        status_tag = _status_tag(body_wo_added)
        readiness = status_tag.group(1).lower() if status_tag else None
        effort_tag = BACKLOG_EFFORT_TAG_RE.search(body_wo_added)
        effort = effort_tag.group(1).lower() if effort_tag else None

        if bold:
            title = bold.group(1).strip()
            rest = bold.group(2).strip()
        else:
            split_sep = re.split(r"\s+[—–-]\s+", body_wo_added, maxsplit=1)
            title = split_sep[0]
            rest = split_sep[1].strip() if len(split_sep) > 1 else ""
        title = _strip_tags(title) or title.strip()
        # The separator follows the tags of a bold title.
        details = _strip_tags(re.sub(r"^[—–-]\s*", "", re.sub(r"^\s*(?:" + BACKLOG_ANY_TAG_RE.pattern + r"\s*)+", "", rest, flags=re.IGNORECASE | re.ASCII).strip()))

        sec_raw = current_h3 or current_h2
        sec_name = (re.split(r"\s*[\(\[]", sec_raw, maxsplit=1)[0].strip() if sec_raw else None)
        items.append({
            "section": sec_name,
            "section_aliases": sorted(current_aliases),
            "title": title,
            "details": details or None,
            "readiness": readiness,
            "effort": effort,
            "added": added,
            "checked": checked,
            "line": line_no,
        })
    _mark_duplicate_titles(items)
    return items, sections


def _parse_frontmatter(text):
    lines = text.splitlines()
    if not lines or lines[0].strip() != "---":
        return {}, text
    meta = {}
    end_idx = None
    for idx in range(1, min(len(lines), 40)):
        if lines[idx].strip() == "---":
            end_idx = idx
            break
        if ":" in lines[idx]:
            key, val = lines[idx].split(":", 1)
            meta[key.strip().lower()] = val.strip().strip("\"'")
    body = "\n".join(lines[end_idx + 1:]) if end_idx is not None else text
    return meta, body


def _explicit_project_names(options, raw_project):
    """Section names of an explicit `project`: the registered name and folder name, or the text itself for a hub section
    without a registered project. Substrings do not count: `wiki` must not select `super-wiki`."""
    common = _sibling("_common")
    projects = _handoff()._registered_projects(options)
    if common.match_projects(projects, raw_project) or common.is_path_query(raw_project) or UUID_RE.fullmatch(raw_project):
        # Raises for an ambiguous project and for an unknown path or UUID.
        matched = common.find_project(projects, raw_project)
        folder = os.path.basename(str(matched.get("path") or "").rstrip("/"))
        return [name for name in (re.sub(r"[\r\n]+", " ", matched["name"]).strip(), folder) if name]
    return [_sanitize_single_line(raw_project, 120, "project")]


def _backlog_project_keys(names):
    return {key for key in map(_backlog_normalize_key, names) if key}


def _hub_section_name(hub_info, names):
    """The first of `names` that already has a hub section, else the first one."""
    path = hub_info.get("backlog_path") if hub_info and hub_info.get("available") else None
    if len(names) > 1 and path and path.is_file():
        _, sections = _parse_backlog_markdown(_read_text_bounded(path) or "")
        for name in names:
            if any(s["level"] == 3 and _backlog_normalize_key(name) in s["aliases"] for s in sections):
                return name
    return names[0]


def _discover_local_backlogs(project_dir):
    found = []
    seen = set()
    for rel in BACKLOG_LOCAL_CANDIDATES:
        candidate = _backlog_safe_child(project_dir, rel, allow_missing=True)
        if candidate is None or not candidate.is_file():
            continue
        try:
            st = os.stat(candidate)
        except OSError:
            continue
        identity = (st.st_dev, st.st_ino)
        if identity in seen:
            continue
        seen.add(identity)
        found.append((rel, candidate))
    return found


def _hub_config_from_options(options):
    hub_raw = getattr(options, "backlog_hub", None)
    if not hub_raw:
        return None
    hub_dir = Path(os.path.realpath(hub_raw))
    if not hub_dir.is_dir():
        return {"configured": True, "available": False, "hub_dir": hub_dir, "name": hub_dir.name,
                "error": "Configured backlog hub folder does not exist"}
    hub_file_rel = getattr(options, "backlog_hub_file", None) or "BACKLOG.md"
    inbox_rel = getattr(options, "backlog_hub_inbox", None)
    backlog_path = _backlog_safe_child(hub_dir, hub_file_rel, allow_missing=True)
    inbox_path = _backlog_safe_child(hub_dir, inbox_rel, allow_missing=True) if inbox_rel else None
    inbox_active = bool(inbox_path and inbox_path.is_dir())
    return {
        "configured": True,
        "available": True,
        "hub_dir": hub_dir,
        "name": hub_dir.name,
        "backlog_file": hub_file_rel,
        "backlog_path": backlog_path,
        "inbox_rel": inbox_rel if inbox_active else None,
        "inbox_path": inbox_path if inbox_active else None,
    }


def _hub_write_mode(hub_info, project_dir):
    if not hub_info or not hub_info.get("available"):
        return None
    same_repo = os.path.realpath(project_dir) == os.path.realpath(hub_info["hub_dir"])
    if hub_info.get("inbox_path") and not same_repo:
        return "inbox"
    return "direct"


def _scan_hub_inbox_notes(hub_info, project_keys, list_all):
    inbox_root = hub_info.get("inbox_path")
    if not inbox_root or not inbox_root.is_dir():
        return []
    hub_name = hub_info["name"]
    folders = []
    hub_inbox = inbox_root / hub_name
    if hub_inbox.is_dir() and not hub_inbox.is_symlink():
        folders.append((f"{hub_info['inbox_rel']}/{hub_name}", hub_inbox, True))
    if list_all:
        for entry in sorted(inbox_root.iterdir()):
            if entry.name.startswith(".") or entry.name in ("done", hub_name) or entry.is_symlink() or not entry.is_dir():
                continue
            folders.append((f"{hub_info['inbox_rel']}/{entry.name}", entry, False))
    else:
        for entry in sorted(inbox_root.iterdir()):
            if entry.name.startswith(".") or entry.name in ("done", hub_name) or entry.is_symlink() or not entry.is_dir():
                continue
            if _backlog_normalize_key(entry.name) in project_keys:
                folders.append((f"{hub_info['inbox_rel']}/{entry.name}", entry, False))

    notes = []
    for rel_folder, folder_path, is_hub_folder in folders:
        for entry in sorted(folder_path.iterdir()):
            if entry.name.startswith(".") or entry.suffix.lower() != ".md" or entry.is_symlink() or not entry.is_file():
                continue
            text = _read_text_bounded(entry)
            if text is None:
                continue
            meta, body = _parse_frontmatter(text)
            note_status = (meta.get("status") or "open").lower()
            if note_status != "open":
                continue
            from_key = _backlog_normalize_key(meta.get("from", ""))
            to_key = _backlog_normalize_key(meta.get("to", ""))
            body_lower = body.lower()
            name_lower = entry.name.lower()
            is_backlog_note = ("backlog" in name_lower) or ("backlog.md" in body_lower) or (not is_hub_folder)
            if not list_all:
                matches_project = (
                    (not is_hub_folder)
                    or (from_key in project_keys)
                    or (to_key in project_keys)
                    or any(k in name_lower or f"### {k}" in body_lower for k in project_keys)
                )
                if not (matches_project and is_backlog_note):
                    continue
            elif is_hub_folder and not is_backlog_note:
                continue

            heading = ""
            excerpt_lines = []
            for bline in body.splitlines():
                stripped = bline.strip()
                if not stripped:
                    continue
                if not heading and stripped.startswith("#"):
                    heading = stripped.lstrip("#").strip()
                else:
                    excerpt_lines.append(stripped)
            notes.append({
                "folder": rel_folder,
                "file": entry.name,
                "from": meta.get("from"),
                "to": meta.get("to"),
                "kind": meta.get("kind"),
                "created": meta.get("created"),
                "status": note_status,
                "mode": meta.get("mode"),
                "heading": heading or entry.stem,
                "text": "\n".join(excerpt_lines),
            })
    return notes


def _one_line(text, limit):
    line = " ".join((text or "").split())
    return line if len(line) <= limit else line[:limit - 1] + "…"


def _note_action(note):
    name, heading = note["file"].lower(), note["heading"].lower()
    named = re.search(r"backlog-(close|update)", name)
    if named:
        return named.group(1)
    if re.match(r"(?:закрыть|close)\b", heading):
        return "close"
    if re.match(r"(?:обновить|update)\b", heading):
        return "update"
    if re.match(r"(?:добавить|add)\b", heading):
        return "add"
    return "note"


def _note_target(note):
    match = BACKLOG_NOTE_TARGET_RE.match(note["heading"])
    return match.group(1).strip() if match else note["heading"]


def _mark_pending_close(items, notes):
    """Set `pending_close` on the parsed hub items that an open inbox close note names."""
    for note in notes:
        if _note_action(note) != "close":
            continue
        section = BACKLOG_NOTE_SECTION_RE.search(note["text"])
        section_key = _backlog_normalize_key(section.group(1)) if section else None
        pool = [item for item in items if not section_key or section_key in item["section_aliases"]]
        target, quoted = _fold(_note_target(note)), _fold(note["text"])
        matched = [item for item in pool if _fold(item["title"]) == target or f"«{_fold(item['title'])}»" in quoted]
        if not matched:
            # close_backlog_item also accepts a unique part of the title.
            matched = [item for item in pool if target in _fold(item["title"])]
            matched = matched if len(matched) == 1 else []
        for item in matched:
            item["pending_close"] = True


def _full_note(note):
    """Today's note entry; a longer text is cut and marked."""
    text = " ".join(note["text"].splitlines())
    out = {key: value for key, value in note.items() if key != "text"}
    out["excerpt"] = text[:BACKLOG_NOTE_EXCERPT_CHARS]
    if len(text) > BACKLOG_NOTE_EXCERPT_CHARS:
        out["excerpt"] += "…"
        out["truncated"] = True
        out["total_chars"] = len(text)
    return out


def _short_note(note):
    return {"file": note["file"], "action": _note_action(note), "created": note["created"],
            "heading": _one_line(_note_target(note), BACKLOG_EXCERPT_CHARS)}


def _short_backlog_item(item):
    """One public item as a short row: the empty fields are left out and long details become an excerpt."""
    out = {key: value for key, value in item.items() if value is not None and key not in ("details", "item_key")}
    details = " ".join((item["details"] or "").split())
    if details:
        out["excerpt"] = _one_line(details, BACKLOG_EXCERPT_CHARS)
        if len(details) > BACKLOG_EXCERPT_CHARS:
            out["details_truncated"] = True
            out["details_chars"] = len(item["details"])
    return out


def _project_ids(options, project_name, project_dir):
    """A function that names the project of an item: the registered project of its hub section, else the current one."""
    given = getattr(options, "backlog_project_id", None)
    registered = [] if given else _handoff()._registered_projects(options)
    current = given or next((p["id"] for p in registered if p.get("path") and os.path.realpath(p["path"]) == str(project_dir)), project_name)
    owners = {}
    for project in registered:
        for key in _backlog_project_keys((project["name"], os.path.basename((project.get("path") or "").rstrip("/")))):
            owners.setdefault(key, project["id"])
    own_keys = _backlog_project_keys((project_name, project_dir.name))

    def project_id(source, item):
        aliases = set(item["section_aliases"])
        if source == "local" or own_keys & aliases:
            return current
        return next((owners[key] for key in sorted(aliases) if key in owners), current)
    return project_id


def _public_backlog_item(item, source, project_id, source_file=None):
    out = {
        "title": item["title"],
        "details": item["details"],
        "readiness": item["readiness"],
        "effort": item["effort"],
        "added": item["added"],
        "line": item["line"],
        "item_key": compute_item_key(project_id(source, item), source, item["section"], item["title"]),
        "content_hash": compute_content_hash(item["title"], item["details"]),
    }
    if item.get("duplicate_title"):
        out["duplicate_title"] = True
    if item.get("section"):
        out["section"] = item["section"]
    if source_file:
        out["file"] = source_file
    if item.get("pending_close"):
        out["pending_close"] = True
    return out


def _matches_status_filter(item, status_filter):
    if status_filter == "all":
        return True
    return item.get("readiness") == status_filter


LIST_BACKLOG_HINT = ("Items, inbox notes or texts are cut. Continue with offset=next_offset, or narrow with source, project or status; "
                     "read one item or note in full with item=<its title or note file>.")


def _page_number(arguments, key, minimum, maximum=None):
    value = arguments.get(key)
    if value is None:
        return None
    if type(value) is not int or value < minimum or (maximum is not None and value > maximum):
        raise ValueError(f"Invalid {key} (expected an integer {minimum}..{maximum})" if maximum else f"Invalid {key} (expected an integer >= {minimum})")
    return value


def _select_item(query, rows):
    """Rows (`(source, entry)`) that `query` names: exact titles first, else a part of a title or details; then the inbox
    notes about them, or the notes the query itself names when no item matches."""
    needle = _fold(query)
    items = [row for row in rows if row[0] != "note"]
    notes = [row for row in rows if row[0] == "note"]
    found = [row for row in items if _fold(row[1]["title"]) == needle]
    if not found:
        found = [row for row in items if needle in _fold(row[1]["title"]) or needle in _fold(row[1]["details"])]
    if len(found) == 1:
        title = _fold(found[0][1]["title"])
        return found, [row for row in notes if title in _fold(row[1]["heading"] + " " + row[1]["text"])]
    if found:
        return found, []
    named = [row for row in notes if row[1]["file"].lower() == needle or _fold(_note_target(row[1])) == needle]
    return [], named or [row for row in notes if needle in _fold(row[1]["heading"] + " " + row[1]["text"])]


def list_backlog(options, arguments, ctx=None):
    if not backlog_read_available(options):
        raise ValueError("Backlog tools are unavailable in this chat")
    if arguments.keys() - {"source", "project", "status", "view", "item", "limit", "offset"}:
        raise ValueError("Unexpected arguments")
    source = arguments.get("source") or "all"
    if source not in ("all", "local", "hub"):
        raise ValueError("Invalid source (expected all, local, or hub)")
    status_filter = arguments.get("status") or "all"
    if status_filter != "all" and status_filter not in BACKLOG_OPEN_STATUSES:
        raise ValueError(f"Invalid status (expected all, {', '.join(BACKLOG_OPEN_STATUSES)})")
    requested_view = arguments.get("view")
    if requested_view not in (None, "short", "full"):
        raise ValueError("Invalid view (expected short or full)")
    view = requested_view or ("short" if ctx is not None and ctx.coordinator else "full")
    query = arguments.get("item")
    if query is not None:
        query = _sanitize_single_line(query, BACKLOG_MAX_QUERY_BYTES, "item")
    limit = _page_number(arguments, "limit", 1, 200)
    offset = _page_number(arguments, "offset", 0) or 0
    raw_project = arguments.get("project")
    if raw_project is not None:
        raw_project = _sanitize_single_line(raw_project, BACKLOG_MAX_PROJECT_BYTES, "project")
    list_all_hub = bool(raw_project and raw_project.lower() == "all")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    explicit = _explicit_project_names(options, raw_project) if raw_project and not list_all_hub else None
    project_keys = _backlog_project_keys(explicit or (project_name, project_dir.name))

    project_id = _project_ids(options, project_name, project_dir)

    result = {
        "untrusted_data": True,
        "project": {"name": project_name, "folder": project_dir.name},
    }
    # Every row in reading order: local items, hub items, then the inbox notes. `limit` and `offset` count these rows.
    rows = []

    if source in ("all", "local"):
        local_files = _discover_local_backlogs(project_dir)
        completed_count = 0
        for rel, path_obj in local_files:
            text = _read_text_bounded(path_obj)
            if text is None:
                continue
            parsed, _ = _parse_backlog_markdown(text)
            for item in parsed:
                if item["checked"]:
                    completed_count += 1
                    continue
                if _matches_status_filter(item, status_filter):
                    rows.append(("local", _public_backlog_item(item, "local", project_id, source_file=rel)))
        result["local"] = {
            "found": bool(local_files),
            "files": [rel for rel, _ in local_files],
            "open_count": len(rows),
            "completed_count": completed_count,
            "items": [],
        }

    if source in ("all", "hub"):
        hub_info = _hub_config_from_options(options)
        if not hub_info:
            result["hub"] = {
                "configured": False,
                "hint": "Configure a central backlog hub in Switchboard Settings → Advanced → Backlog",
            }
        elif not hub_info.get("available"):
            result["hub"] = {"configured": True, "available": False, "error": hub_info["error"]}
        else:
            hub_items = []
            matched_sections = []
            available_sections = []
            completed_count = 0
            backlog_path = hub_info["backlog_path"]
            if backlog_path and backlog_path.is_file():
                text = _read_text_bounded(backlog_path) or ""
                parsed, sections = _parse_backlog_markdown(text)
                available_sections = [s["name"] for s in sections if s["level"] == 3] or [s["name"] for s in sections]
                if not list_all_hub:
                    matched_sections = [s["name"] for s in sections if project_keys & set(s["aliases"])]
                else:
                    matched_sections = available_sections
                for item in parsed:
                    if item["checked"]:
                        completed_count += 1
                        continue
                    if not list_all_hub:
                        if not (project_keys & set(item["section_aliases"])):
                            continue
                    hub_items.append(item)
            notes = _scan_hub_inbox_notes(hub_info, project_keys, list_all_hub)
            _mark_pending_close(hub_items, notes)
            hub_items = [item for item in hub_items if _matches_status_filter(item, status_filter)]
            result["hub"] = {
                "configured": True,
                "available": True,
                "name": hub_info["name"],
                "backlog_file": hub_info["backlog_file"],
                "write_mode": _hub_write_mode(hub_info, project_dir),
                "matched_sections": matched_sections,
                "available_sections": available_sections,
                "open_count": len(hub_items),
                "completed_count": completed_count,
                "items": [],
                "pending_inbox_notes": [],
            }
            rows += [("hub", _public_backlog_item(item, "hub", project_id)) for item in hub_items]
            budgeted = ctx is not None and ctx.max_observation_bytes is not None
            unpaged = query is None and view == "full" and limit is None and not offset and not budgeted
            if unpaged and len(notes) > BACKLOG_MAX_NOTES:
                result["hub"]["omitted_inbox_notes"] = len(notes) - BACKLOG_MAX_NOTES
                result["truncation_hint"] = "More inbox notes are open. Pass view=short, or limit and offset, to list them all."
                notes = notes[:BACKLOG_MAX_NOTES]
            rows += [("note", note) for note in notes]

    single = False
    if query is not None:
        items, notes = _select_item(query, rows)
        rows = items + notes
        single = len(items) == 1 or (not items and len(notes) == 1)
        result["matches"] = len(items) or len(notes)
        if not rows:
            result["item_hint"] = "No open item or inbox note matches. Try a shorter part of the title, project='all', or list without item."
        elif single:
            view = "full"
        else:
            view = requested_view or "short"
            result["item_hint"] = ("Several entries match. Pass the exact title, or source and project, to read one in full; "
                                   "view='full' returns the details of all.")
    if view == "short":
        rows = [(kind, _short_note(entry) if kind == "note" else _short_backlog_item(entry)) for kind, entry in rows]
    elif not single:
        rows = [(kind, _full_note(entry) if kind == "note" else entry) for kind, entry in rows]

    page = rows[offset:offset + limit] if limit is not None else rows[offset:]

    def fill(count):
        for key, kind, field in (("local", "local", "items"), ("hub", "hub", "items"), ("hub", "note", "pending_inbox_notes")):
            if field in result.get(key, {}):
                result[key][field] = [entry for row_kind, entry in page[:count] if row_kind == kind]
        end = offset + count
        if offset or end < len(rows):
            result["offset"] = offset
            result["next_offset"] = end if end < len(rows) else None
            result["omitted_items"] = len(rows) - end if end < len(rows) else 0
            if end < len(rows):
                result["truncation_hint"] = LIST_BACKLOG_HINT

    count = len(page)
    fill(count)
    if ctx is not None and ctx.max_observation_bytes is not None:
        common = _sibling("_common")
        requested = sum(len(entry.get("details") or entry.get("text") or "") for _, entry in page) if single else None
        budget = common.effective_budget(ctx.max_observation_bytes, requested_chars=requested)
        while count > 1 and common.utf8_json_bytes(result) > budget:
            count -= 1
            result["truncated"] = True
            fill(count)
        # One row alone can still be too large: its text is shortened and marked.
        common.shape_utf8_budget(result, budget, text_fields=("details", "text", "excerpt", "heading"), hint=LIST_BACKLOG_HINT)
    return result


def _format_backlog_bullet(title, details, status, effort, existing_text=""):
    today = datetime.now().strftime("%Y-%m-%d")
    use_ru = bool(re.search(r"[А-Яа-яЁё]|добавлено", existing_text + " " + title + " " + (details or "")))
    date_tag = f"_(добавлено {today})_" if use_ru else f"_(added {today})_"
    tags = f"[{status}]" + (f" [{effort}]" if effort else "")
    if details:
        single_details = " ".join(details.split())
        return f"- [ ] **{title}** {tags} — {single_details} {date_tag}"
    return f"- [ ] **{title}** {tags} {date_tag}"


def _write_unique_inbox_note(inbox_dir, prefix, slug, content):
    os.makedirs(inbox_dir, mode=0o755, exist_ok=True)
    if inbox_dir.is_symlink() or not inbox_dir.is_dir():
        raise ValueError("Invalid hub inbox folder")
    today = datetime.now().strftime("%Y-%m-%d")
    for suffix_num in range(1, 100):
        suffix = "" if suffix_num == 1 else f"-{suffix_num}"
        filename = f"{today}-{prefix}-{slug}{suffix}.md"
        target = inbox_dir / filename
        try:
            descriptor = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        except FileExistsError:
            continue
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(content.encode("utf-8"))
            stream.flush()
            os.fsync(stream.fileno())
        return target
    raise ValueError("Could not allocate a unique inbox note filename")


def _insert_bullet_into_section(existing_text, bullet, section_name=None):
    lines = existing_text.splitlines()
    if not section_name:
        if not existing_text.strip():
            return f"# Backlog\n\n{bullet}\n"
        out = list(lines)
        while out and not out[-1].strip():
            out.pop()
        out.append(bullet)
        return "\n".join(out).rstrip("\n") + "\n"

    target_key = _backlog_normalize_key(section_name)
    insert_at = None
    in_section = False
    for idx, line in enumerate(lines):
        heading = BACKLOG_HEADING_RE.match(line)
        if heading:
            level, title = len(heading.group(1)), heading.group(2).strip()
            if in_section:
                insert_at = idx
                break
            if level == 3 and target_key in _section_aliases(title):
                in_section = True
                insert_at = idx + 1
        elif in_section and line.strip():
            insert_at = idx + 1
    if in_section and insert_at is not None:
        out = lines[:insert_at] + [bullet] + lines[insert_at:]
        return "\n".join(out).rstrip("\n") + "\n"

    # Append a new ### section cleanly before "## Идеи..." if present, else at EOF.
    out = list(lines)
    if out and out[-1].strip():
        out.append("")
    out.append(f"### {section_name}")
    out.append(bullet)
    return "\n".join(out).rstrip("\n") + "\n"


def add_backlog_item(options, arguments):
    if not backlog_write_available(options):
        raise ValueError("Backlog writes are unavailable in this role")
    if arguments.keys() - {"title", "details", "status", "effort", "source", "project"}:
        raise ValueError("Unexpected arguments")
    title = _sanitize_single_line(arguments.get("title"), BACKLOG_MAX_TITLE_BYTES, "title")
    details = _sanitize_multi_line(arguments.get("details"), BACKLOG_MAX_DETAILS_BYTES, "details", required=False)
    status = arguments.get("status") or "ready"
    if status not in BACKLOG_OPEN_STATUSES:
        raise ValueError(f"Invalid status (expected {', '.join(BACKLOG_OPEN_STATUSES)})")
    effort = arguments.get("effort")
    if effort is not None and effort not in ("light", "heavy"):
        raise ValueError("Invalid effort (expected light or heavy)")
    source = arguments.get("source") or "auto"
    if source not in ("auto", "local", "hub"):
        raise ValueError("Invalid source (expected auto, local, or hub)")
    target_project = arguments.get("project")
    if target_project is not None:
        target_project = _sanitize_single_line(target_project, BACKLOG_MAX_PROJECT_BYTES, "project")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    local_files = _discover_local_backlogs(project_dir)
    hub_info = _hub_config_from_options(options)
    section_name = _hub_section_name(hub_info, _explicit_project_names(options, target_project)) if target_project else project_name

    if source == "auto":
        if local_files:
            resolved_source = "local"
        elif hub_info and hub_info.get("available"):
            resolved_source = "hub"
        else:
            resolved_source = "local"
    else:
        resolved_source = source

    if resolved_source == "local":
        rel, target_path = local_files[0] if local_files else ("BACKLOG.md", _backlog_safe_child(project_dir, "BACKLOG.md", allow_missing=True))
        with _exclusive_file_lock(_backlog_lock_path(target_path)):
            existing = _read_text_bounded(target_path) if target_path.exists() else ""
            bullet = _format_backlog_bullet(title, details, status, effort, existing or "")
            updated = _insert_bullet_into_section(existing or "", bullet, section_name=None)
            _atomic_write_text(target_path, updated)
        return {"added": True, "source": "local", "mode": "direct", "file": rel, "entry": bullet}

    if not hub_info or not hub_info.get("available"):
        raise ValueError("Central backlog hub is not configured or unavailable")
    mode = _hub_write_mode(hub_info, project_dir)
    backlog_path = hub_info["backlog_path"]
    existing_hub = _read_text_bounded(backlog_path) if (backlog_path and backlog_path.is_file()) else ""
    bullet = _format_backlog_bullet(title, details, status, effort, existing_hub or "")

    if mode == "inbox":
        today = datetime.now().strftime("%Y-%m-%d")
        chat_ref = f"switchboard-chat:{options.chat}" if options.chat else "Switchboard"
        note_body = (
            f"---\n"
            f"from: {project_name}\n"
            f"to: {hub_info['name']}\n"
            f"kind: task\n"
            f"created: {today}\n"
            f"status: open\n"
            f"mode: send\n"
            f"---\n\n"
            f"# Добавить в `{hub_info['backlog_file']}` задачу: {title}\n\n"
            f"- **Что изменить:** добавить пункт в секцию `### {section_name}` файла `{hub_info['backlog_file']}`:\n"
            f"  - `{bullet}`\n"
            f"- **Откуда:** {chat_ref} (проект `{project_name}`, {today}).\n"
        )
        inbox_dir = hub_info["inbox_path"] / hub_info["name"]
        note_path = _write_unique_inbox_note(inbox_dir, "backlog", _backlog_slug(title), note_body)
        rel_note = f"{hub_info['inbox_rel']}/{hub_info['name']}/{note_path.name}"
        return {"added": True, "source": "hub", "mode": "inbox", "note_file": rel_note, "section": section_name, "entry": bullet}

    with _exclusive_file_lock(_backlog_lock_path(backlog_path)):
        existing = _read_text_bounded(backlog_path) if backlog_path.is_file() else ""
        updated = _insert_bullet_into_section(existing or "", bullet, section_name=section_name)
        _atomic_write_text(backlog_path, updated)
    return {"added": True, "source": "hub", "mode": "direct", "file": hub_info["backlog_file"], "section": section_name, "entry": bullet}


def _find_matching_open_items(items, query, section_keys=None):
    q = query.strip().lower()
    open_items = [it for it in items if not it["checked"]]
    if section_keys is not None:
        open_items = [it for it in open_items if section_keys & set(it["section_aliases"])]
    exact = [it for it in open_items if it["title"].strip().lower() == q]
    if exact:
        return exact
    return [it for it in open_items if q in it["title"].strip().lower() or (it["details"] and q in it["details"].lower())]


def _mark_line_checked(text, line_no, resolution=None):
    lines = text.splitlines()
    if line_no < 1 or line_no > len(lines):
        raise ValueError("Matched backlog line is out of range")
    original = lines[line_no - 1]
    updated_line = re.sub(r"^(\s*[-*]\s+)\[ \]", r"\1[x]", original, count=1)
    if updated_line == original:
        raise ValueError("Backlog item is already checked")
    if resolution:
        today = datetime.now().strftime("%Y-%m-%d")
        clean_res = " ".join(resolution.split())
        updated_line = f"{updated_line} — done {today}: {clean_res}"
    lines[line_no - 1] = updated_line
    return "\n".join(lines).rstrip("\n") + "\n", updated_line


def _write_close_note(options, hub_info, project_name, section_name, title, resolution, checked=""):
    """Asks the hub to close an item. `checked` is one more line of the note. Returns the note's path inside the hub."""
    today = datetime.now().strftime("%Y-%m-%d")
    chat_ref = f"switchboard-chat:{options.chat}" if options.chat else "Switchboard"
    res_line = f"- **Итог / проверка:** {' '.join(resolution.split())}\n" if resolution else ""
    note_body = (
        f"---\n"
        f"from: {project_name}\n"
        f"to: {hub_info['name']}\n"
        f"kind: task\n"
        f"created: {today}\n"
        f"status: open\n"
        f"mode: send\n"
        f"---\n\n"
        f"# Закрыть задачу в `{hub_info['backlog_file']}`: {title}\n\n"
        f"- **Что изменить:** закрыть/удалить пункт «{title}» в секции `### {section_name}` файла `{hub_info['backlog_file']}` (и закрыть связанную открытую записку в `inbox/`, если пункт ещё не был перенесён).\n"
        f"{res_line}{checked}"
        f"- **Откуда:** {chat_ref} (проект `{project_name}`, {today}).\n"
    )
    inbox_dir = hub_info["inbox_path"] / hub_info["name"]
    note_path = _write_unique_inbox_note(inbox_dir, "backlog-close", _backlog_slug(title), note_body)
    return f"{hub_info['inbox_rel']}/{hub_info['name']}/{note_path.name}"


def close_backlog_item(options, arguments):
    if not backlog_write_available(options):
        raise ValueError("Backlog writes are unavailable in this role")
    if arguments.keys() - {"item", "resolution", "source", "project"}:
        raise ValueError("Unexpected arguments")
    query = _sanitize_single_line(arguments.get("item"), BACKLOG_MAX_TITLE_BYTES, "item")
    resolution = _sanitize_multi_line(arguments.get("resolution"), BACKLOG_MAX_DETAILS_BYTES, "resolution", required=False)
    source = arguments.get("source") or "auto"
    if source not in ("auto", "local", "hub"):
        raise ValueError("Invalid source (expected auto, local, or hub)")
    target_project = arguments.get("project")
    if target_project is not None:
        target_project = _sanitize_single_line(target_project, BACKLOG_MAX_PROJECT_BYTES, "project")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    explicit = _explicit_project_names(options, target_project) if target_project else None
    project_keys = _backlog_project_keys(explicit or (project_name, project_dir.name))

    local_matches = []
    if source in ("auto", "local"):
        for rel, path_obj in _discover_local_backlogs(project_dir):
            text = _read_text_bounded(path_obj) or ""
            parsed, _ = _parse_backlog_markdown(text)
            for match in _find_matching_open_items(parsed, query):
                local_matches.append((rel, path_obj, match))

    hub_info = _hub_config_from_options(options)
    section_name = _hub_section_name(hub_info, explicit) if explicit else project_name
    hub_matches = []
    if source in ("auto", "hub") and hub_info and hub_info.get("available"):
        backlog_path = hub_info["backlog_path"]
        if backlog_path and backlog_path.is_file():
            text = _read_text_bounded(backlog_path) or ""
            parsed, _ = _parse_backlog_markdown(text)
            hub_matches = _find_matching_open_items(parsed, query, section_keys=project_keys)

    if source == "auto":
        if local_matches and hub_matches:
            raise ValueError("Item matches both local and hub backlogs; pass source='local' or source='hub'")
        resolved_source = "local" if local_matches else ("hub" if (hub_matches or (hub_info and hub_info.get("available"))) else "local")
    else:
        resolved_source = source

    if resolved_source == "local":
        if not local_matches:
            raise ValueError(f"No open local backlog item matches '{query}'")
        if len(local_matches) > 1:
            titles = "; ".join(m[2]["title"] for m in local_matches[:5])
            raise ValueError(f"Multiple local backlog items match '{query}': {titles}")
        rel, path_obj, matched = local_matches[0]
        with _exclusive_file_lock(_backlog_lock_path(path_obj)):
            current_text = _read_text_bounded(path_obj) or ""
            reparsed, _ = _parse_backlog_markdown(current_text)
            fresh = _find_matching_open_items(reparsed, matched["title"])
            if len(fresh) != 1:
                raise ValueError("Backlog file changed concurrently; retry after calling list_backlog")
            updated_text, closed_line = _mark_line_checked(current_text, fresh[0]["line"], resolution=resolution)
            _atomic_write_text(path_obj, updated_text)
        return {"closed": True, "source": "local", "mode": "direct", "file": rel, "title": matched["title"], "entry": closed_line}

    if not hub_info or not hub_info.get("available"):
        raise ValueError("Central backlog hub is not configured or unavailable")
    if len(hub_matches) > 1:
        titles = "; ".join(m["title"] for m in hub_matches[:5])
        raise ValueError(f"Multiple hub backlog items match '{query}': {titles}")

    mode = _hub_write_mode(hub_info, project_dir)
    matched_title = hub_matches[0]["title"] if hub_matches else query
    if mode == "inbox":
        rel_note = _write_close_note(options, hub_info, project_name, section_name, matched_title, resolution)
        return {"closed": True, "source": "hub", "mode": "inbox", "note_file": rel_note, "section": section_name, "title": matched_title}

    if not hub_matches:
        raise ValueError(f"No open hub backlog item matches '{query}' in section '{section_name}'")
    backlog_path = hub_info["backlog_path"]
    with _exclusive_file_lock(_backlog_lock_path(backlog_path)):
        current_text = _read_text_bounded(backlog_path) or ""
        reparsed, _ = _parse_backlog_markdown(current_text)
        fresh = _find_matching_open_items(reparsed, hub_matches[0]["title"], section_keys=project_keys)
        if len(fresh) != 1:
            raise ValueError("Hub backlog file changed concurrently; retry after calling list_backlog")
        updated_text, closed_line = _mark_line_checked(current_text, fresh[0]["line"], resolution=resolution)
        _atomic_write_text(backlog_path, updated_text)
    return {"closed": True, "source": "hub", "mode": "direct", "file": hub_info["backlog_file"], "section": section_name, "title": matched_title, "entry": closed_line}


def _updated_line(line, status, details_append):
    """The bullet with a new status tag and more details; its effort and date tags stay."""
    start = BACKLOG_CHECKBOX_RE.match(line).start(3)
    head, body = line[:start], line[start:].rstrip()
    if status:
        tag = _status_tag(body)
        bold = BACKLOG_BOLD_RE.match(body)
        if tag:
            body = f"{body[:tag.start()]}[{status}]{body[tag.end():]}"
        elif bold:
            body = f"{body[:bold.start(2)]} [{status}]{body[bold.start(2):]}"
        else:
            separator = re.search(r"\s+[—–-]\s+", body) or BACKLOG_ADDED_RE.search(body)
            at = separator.start() if separator else len(body)
            body = f"{body[:at].rstrip()} [{status}] {body[at:].lstrip()}".rstrip()
    if details_append:
        date = BACKLOG_ADDED_RE.search(body)
        at = date.start() if date else len(body)
        has_details = _parse_backlog_markdown(f"- [ ] {body}")[0][0]["details"]
        body = f"{body[:at].rstrip()} {'' if has_details else '— '}{details_append} {body[at:]}".rstrip()
    return head + body


def _check_update(item, status, expected_content_hash, allow_promotion):
    if expected_content_hash and compute_content_hash(item["title"], item["details"]) != expected_content_hash:
        raise BacklogUpdateError("conflict", "The backlog item changed (content_hash differs); read it again with list_backlog")
    if status == "ready" and item["readiness"] == "needs_decision" and not allow_promotion:
        raise BacklogUpdateError("promotion_refused", "Only the user can move an item from needs_decision to ready in Switchboard")


def update_backlog_item(options, arguments, allow_promotion=False):
    """Changes the status or adds details to one open item. Only the app itself passes `allow_promotion`, for a decision it
    saw the user make."""
    if not backlog_write_available(options):
        raise ValueError("Backlog writes are unavailable in this role")
    if arguments.keys() - {"item", "status", "details_append", "expected_content_hash", "source", "project"}:
        raise ValueError("Unexpected arguments")
    query = _sanitize_single_line(arguments.get("item"), BACKLOG_MAX_QUERY_BYTES, "item")
    status = arguments.get("status")
    if status is not None and status not in BACKLOG_OPEN_STATUSES:
        raise ValueError(f"Invalid status (expected {', '.join(BACKLOG_OPEN_STATUSES)})")
    details_append = _sanitize_multi_line(arguments.get("details_append"), BACKLOG_MAX_DETAILS_BYTES, "details_append", required=False)
    if details_append:
        # A tag or date inside the text must not become the item's own.
        details_append = BACKLOG_ANY_TAG_RE.sub(r"\1", BACKLOG_ADDED_RE.sub(r"\1", " ".join(details_append.split())))
    if status is None and not details_append:
        raise ValueError("Pass status or details_append")
    expected = arguments.get("expected_content_hash")
    if expected is not None and (not isinstance(expected, str) or not BACKLOG_HASH_RE.fullmatch(expected)):
        raise ValueError("Invalid expected_content_hash (64 hex characters)")
    source = arguments.get("source") or "auto"
    if source not in ("auto", "local", "hub"):
        raise ValueError("Invalid source (expected auto, local, or hub)")
    target_project = arguments.get("project")
    if target_project is not None:
        target_project = _sanitize_single_line(target_project, BACKLOG_MAX_PROJECT_BYTES, "project")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    explicit = _explicit_project_names(options, target_project) if target_project else None
    project_keys = _backlog_project_keys(explicit or (project_name, project_dir.name))
    hub_info = _hub_config_from_options(options)
    hub_available = bool(hub_info and hub_info.get("available"))

    # `(source, file name, path, section keys, item)`
    matches = []
    hub_text = ""
    if source in ("auto", "local"):
        for rel, path in _discover_local_backlogs(project_dir):
            parsed, _ = _parse_backlog_markdown(_read_text_bounded(path) or "")
            matches += [("local", rel, path, None, item) for item in _find_matching_open_items(parsed, query)]
    if source in ("auto", "hub") and hub_available and hub_info["backlog_path"].is_file():
        path = hub_info["backlog_path"]
        hub_text = _read_text_bounded(path) or ""
        parsed, _ = _parse_backlog_markdown(hub_text)
        matches += [("hub", hub_info["backlog_file"], path, project_keys, item)
                    for item in _find_matching_open_items(parsed, query, section_keys=project_keys)]
    if len({match[0] for match in matches}) > 1:
        raise BacklogUpdateError("ambiguous", "Item matches both local and hub backlogs; pass source='local' or source='hub'")
    if len(matches) > 1:
        titles = "; ".join(match[4]["title"] for match in matches[:5])
        raise BacklogUpdateError("ambiguous", f"Multiple {matches[0][0]} backlog items match '{query}': {titles}. Pass the exact title; rename items with the same title first")
    if source == "hub" and not hub_available:
        raise ValueError("Central backlog hub is not configured or unavailable")
    resolved_source = matches[0][0] if matches else ("local" if source == "local" or not hub_available else "hub")

    mode = _hub_write_mode(hub_info, project_dir) if resolved_source == "hub" else "direct"
    # An item that waits in the inbox itself is not in the hub file: nothing proves its content or status.
    if not matches and (mode != "inbox" or expected or status == "ready"):
        raise BacklogUpdateError("not_found", f"No open {resolved_source} backlog item matches '{query}'")
    project_id = _project_ids(options, project_name, project_dir)

    def described(item, updated=None):
        updated = updated or item
        return {"title": item["title"], "section": item["section"], "status": status or item["readiness"], "previous_status": item["readiness"],
                "item_key": compute_item_key(project_id(resolved_source, item), resolved_source, item["section"], item["title"]),
                "previous_content_hash": compute_content_hash(item["title"], item["details"]),
                "content_hash": compute_content_hash(updated["title"], updated["details"])}

    if mode == "inbox":
        matched = matches[0][4] if matches else None
        if matched:
            _check_update(matched, status, expected, allow_promotion)
        title = matched["title"] if matched else query
        section_name = _hub_section_name(hub_info, explicit) if explicit else ((matched or {}).get("section") or project_name)
        today = datetime.now().strftime("%Y-%m-%d")
        chat_ref = f"switchboard-chat:{options.chat}" if options.chat else "Switchboard"
        changes = (f"- **Новый статус:** `[{status}]`\n" if status else "") + (f"- **Добавить в описание:** {details_append}\n" if details_append else "")
        if details_append:
            changes += "- **Hub processor:** append the details text verbatim at the end of the description, before the date tag, so that Switchboard's `content_hash` matches.\n"
        applied = {}
        if matched:
            entry = _updated_line(hub_text.splitlines()[matched["line"] - 1], status, details_append)
            updated = _parse_backlog_markdown(entry)[0][0]
            applied_hash = compute_content_hash(updated["title"], updated["details"])
            if applied_hash != compute_content_hash(matched["title"], matched["details"]):
                applied["expected_applied_content_hash"] = applied_hash
            changes += f"- **Проверка (`content_hash` на момент записи):** `{compute_content_hash(matched['title'], matched['details'])}`\n"
        note_body = (
            f"---\n"
            f"from: {project_name}\n"
            f"to: {hub_info['name']}\n"
            f"kind: task\n"
            f"created: {today}\n"
            f"status: open\n"
            f"mode: send\n"
            f"---\n\n"
            f"# Обновить задачу в `{hub_info['backlog_file']}`: {title}\n\n"
            f"- **Что изменить:** обновить пункт «{title}» в секции `### {section_name}` файла `{hub_info['backlog_file']}`, сохранив теги трудоёмкости и дату.\n"
            f"{changes}"
            f"- **Откуда:** {chat_ref} (проект `{project_name}`, {today}).\n"
        )
        note_path = _write_unique_inbox_note(hub_info["inbox_path"] / hub_info["name"], "backlog-update", _backlog_slug(title), note_body)
        # The hub file is unchanged, so the hash stays that of the file until the note is applied.
        return {"updated": True, "source": "hub", "mode": "inbox", "note_file": f"{hub_info['inbox_rel']}/{hub_info['name']}/{note_path.name}",
                **(described(matched) if matched else {"title": title, "section": section_name, "status": status}), **applied}

    _, rel, path, section_keys, matched = matches[0]
    with _exclusive_file_lock(_backlog_lock_path(path)):
        text = _read_text_bounded(path) or ""
        parsed, _ = _parse_backlog_markdown(text)
        fresh = [item for item in _find_matching_open_items(parsed, matched["title"], section_keys=section_keys)
                 if _fold(item["title"]) == _fold(matched["title"])]
        if len(fresh) != 1:
            raise BacklogUpdateError("conflict", "Backlog file changed concurrently; retry after calling list_backlog")
        _check_update(fresh[0], status, expected, allow_promotion)
        lines = text.splitlines(keepends=True)
        original = lines[fresh[0]["line"] - 1]
        line = original.splitlines()[0]
        entry = _updated_line(line, status, details_append)
        lines[fresh[0]["line"] - 1] = entry + original[len(line):]
        updated = _parse_backlog_markdown(entry)[0][0]
        _atomic_write_text(path, "".join(lines))
    return {"updated": True, "source": resolved_source, "mode": "direct", "file": rel, **described(fresh[0], updated), "entry": entry}


def host_close_backlog_item(options, arguments):
    """Closes one open item for the app itself. Unlike `close_backlog_item`, it takes only an exact title, compares
    `expected_content_hash` under the lock, and refuses with a code."""
    if not backlog_write_available(options):
        raise ValueError("Backlog writes are unavailable in this role")
    if arguments.keys() - {"item", "resolution", "expected_content_hash", "source", "project"}:
        raise ValueError("Unexpected arguments")
    title = _sanitize_single_line(arguments.get("item"), BACKLOG_MAX_QUERY_BYTES, "item")
    resolution = _sanitize_multi_line(arguments.get("resolution"), BACKLOG_MAX_DETAILS_BYTES, "resolution", required=False)
    expected = arguments.get("expected_content_hash")
    if expected is not None and (not isinstance(expected, str) or not BACKLOG_HASH_RE.fullmatch(expected)):
        raise ValueError("Invalid expected_content_hash (64 hex characters)")
    source = arguments.get("source") or "auto"
    if source not in ("auto", "local", "hub"):
        raise ValueError("Invalid source (expected auto, local, or hub)")
    target_project = arguments.get("project")
    if target_project is not None:
        target_project = _sanitize_single_line(target_project, BACKLOG_MAX_PROJECT_BYTES, "project")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    explicit = _explicit_project_names(options, target_project) if target_project else None
    project_keys = _backlog_project_keys(explicit or (project_name, project_dir.name))
    hub_info = _hub_config_from_options(options)
    hub_available = bool(hub_info and hub_info.get("available"))
    if source == "hub" and not hub_available:
        raise ValueError("Central backlog hub is not configured or unavailable")

    def open_items(text, section_keys):
        return [item for item in _parse_backlog_markdown(text)[0] if not item["checked"] and _fold(item["title"]) == _fold(title)
                and (section_keys is None or section_keys & set(item["section_aliases"]))]

    # `(source, file name, path, section keys)`
    files = [("local", rel, path, None) for rel, path in _discover_local_backlogs(project_dir)] if source in ("auto", "local") else []
    if source in ("auto", "hub") and hub_available and hub_info["backlog_path"].is_file():
        files.append(("hub", hub_info["backlog_file"], hub_info["backlog_path"], project_keys))
    matches = [entry for entry in files for _ in open_items(_read_text_bounded(entry[2]) or "", entry[3])]
    if not matches:
        raise BacklogUpdateError("not_found", f"No open backlog item has the title '{title}'")
    if len(matches) > 1:
        raise BacklogUpdateError("ambiguous", f"Several open backlog items have the title '{title}'; pass source or rename them")

    resolved_source, rel, path, section_keys = matches[0]
    with _exclusive_file_lock(_backlog_lock_path(path)):
        text = _read_text_bounded(path) or ""
        fresh = open_items(text, section_keys)
        if len(fresh) != 1:
            raise BacklogUpdateError("conflict", "Backlog file changed concurrently; read it again")
        item = fresh[0]
        _check_update(item, None, expected, False)
        content_hash = compute_content_hash(item["title"], item["details"])
        result = {"closed": True, "source": resolved_source, "mode": "direct", "title": item["title"], "section": item["section"],
                  "item_key": compute_item_key(_project_ids(options, project_name, project_dir)(resolved_source, item), resolved_source, item["section"], item["title"]),
                  "content_hash": content_hash}
        if resolved_source == "hub" and _hub_write_mode(hub_info, project_dir) == "inbox":
            section_name = _hub_section_name(hub_info, explicit) if explicit else (item["section"] or project_name)
            checked = f"- **Проверка (`content_hash` на момент записи):** `{content_hash}`\n"
            return {**result, "mode": "inbox", "note_file": _write_close_note(options, hub_info, project_name, section_name, item["title"], resolution, checked)}
        # Only this line changes; the other lines keep their endings.
        lines = text.splitlines(keepends=True)
        original = lines[item["line"] - 1]
        line = original.splitlines()[0]
        entry, _ = _mark_line_checked(line, 1, resolution=resolution)
        entry = entry.rstrip("\n")
        lines[item["line"] - 1] = entry + original[len(line):]
        _atomic_write_text(path, "".join(lines))
    return {**result, "file": rel, "entry": entry}


def host_main(argv=None):
    """Called by the app itself, never by an agent: JSON in, JSON out."""
    parser = argparse.ArgumentParser(allow_abbrev=False)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--host-update", action="store_true", help="update_backlog_item with the JSON arguments from stdin")
    action.add_argument("--host-close", action="store_true", help="host_close_backlog_item with the JSON arguments from stdin")
    action.add_argument("--host-list", action="store_true", help="list_backlog with the JSON arguments from stdin")
    parser.add_argument("--project-dir", required=True)
    parser.add_argument("--project-name")
    parser.add_argument("--project-id", required=True)
    parser.add_argument("--hub-dir")
    parser.add_argument("--hub-file")
    parser.add_argument("--hub-inbox")
    parser.add_argument("--allow-promotion", action="store_true", help="the app saw the user make this decision")
    args = parser.parse_args(argv)
    options = argparse.Namespace(
        backlog_project=args.project_dir, backlog_project_name=args.project_name, backlog_project_id=args.project_id, backlog_hub=args.hub_dir,
        backlog_hub_file=args.hub_file, backlog_hub_inbox=args.hub_inbox, backlog_allow_writes=args.host_update or args.host_close, chat="", root=None, snapshot=None)
    try:
        arguments = json.loads(sys.stdin.buffer.read(64 * 1024) or b"{}")
        if not isinstance(arguments, dict):
            raise ValueError("Arguments must be an object")
        result = (update_backlog_item(options, arguments, allow_promotion=args.allow_promotion) if args.host_update
                  else host_close_backlog_item(options, arguments) if args.host_close
                  else list_backlog(options, arguments))
    except (ValueError, TypeError, OSError, RuntimeError) as error:
        print(json.dumps({"error": str(error), "code": getattr(error, "code", "failed")}, ensure_ascii=False), file=sys.stderr)
        return 1
    sys.stdout.buffer.write(json.dumps(result, ensure_ascii=False).encode("utf-8") + b"\n")
    return 0


if __name__ == "__main__":
    sys.exit(host_main())
