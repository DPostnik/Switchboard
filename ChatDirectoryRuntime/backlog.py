"""App-owned project backlog tools (`list_backlog`, `add_backlog_item`, `close_backlog_item`).

Sibling module loaded lazily by `ChatDirectoryRuntime/server.py` under `/usr/bin/python3 -I -B`.
Reuses text sanitization and file locking helpers from `handoff.py` without depending on `_common.py`.
"""
import sys

sys.dont_write_bytecode = True

import contextlib
import hashlib
import importlib.util
import os
import re
import stat
import tempfile
import uuid
from datetime import datetime
from pathlib import Path

_HANDOFF_MODULE = None


def _handoff():
    global _HANDOFF_MODULE
    if _HANDOFF_MODULE is not None:
        return _HANDOFF_MODULE
    existing = sys.modules.get("_swb_chatdir_handoff")
    if existing is not None:
        _HANDOFF_MODULE = existing
        return _HANDOFF_MODULE
    mod_path = os.path.join(os.path.dirname(os.path.realpath(__file__)), "handoff.py")
    spec = importlib.util.spec_from_file_location("_swb_chatdir_handoff", mod_path)
    if spec is None or spec.loader is None:
        raise RuntimeError("Runtime module handoff.py is unavailable / Модуль handoff.py недоступен")
    module = importlib.util.module_from_spec(spec)
    sys.modules["_swb_chatdir_handoff"] = module
    try:
        spec.loader.exec_module(module)
    except Exception as exc:
        sys.modules.pop("_swb_chatdir_handoff", None)
        raise RuntimeError(f"Failed to load handoff.py: {exc} / Ошибка загрузки handoff.py: {exc}") from None
    _HANDOFF_MODULE = module
    return _HANDOFF_MODULE


def _sanitize_single_line(raw, max_bytes, field_name):
    return _handoff()._sanitize_single_line(raw, max_bytes, field_name)


def _sanitize_multi_line(raw, max_bytes, field_name, required=True):
    return _handoff()._sanitize_multi_line(raw, max_bytes, field_name, required=required)


def _exclusive_file_lock(lock_path):
    return _handoff()._exclusive_file_lock(lock_path)


BACKLOG_LOCAL_CANDIDATES = (
    "BACKLOG.md", "backlog.md", "docs/backlog.md", "docs/BACKLOG.md",
    "TODO.md", "todo.md", "docs/TODO.md", "docs/todo.md",
)
BACKLOG_MAX_FILE_BYTES = 512 * 1024
BACKLOG_MAX_TITLE_BYTES = 240
BACKLOG_MAX_DETAILS_BYTES = 4000
BACKLOG_MAX_NOTES = 40
BACKLOG_CHECKBOX_RE = re.compile(r"^(\s*[-*]\s+)\[([ xX])\]\s+(.+)$")
BACKLOG_HEADING_RE = re.compile(r"^(#{2,3})\s+(.+?)\s*$")
BACKLOG_ADDED_RE = re.compile(r"_\((?:добавлено|added)\s+(\d{4}-\d{2}-\d{2})\)_", re.IGNORECASE)
BACKLOG_BOLD_RE = re.compile(r"^\*\*(.+?)\*\*(.*)$")
BACKLOG_WIKILINK_RE = re.compile(r"\[\[(?:projects/)?([^\]|]+)(?:\|[^\]]+)?\]\]")
CYRILLIC_TRANSLIT = {
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "zh", "з": "z", "и": "i",
    "й": "y", "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t",
    "у": "u", "ф": "f", "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sch", "ъ": "", "ы": "y", "ь": "",
    "э": "e", "ю": "yu", "я": "ya",
}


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
        raise ValueError("Invalid relative path / Недопустимый относительный путь")
    cleaned = rel_path.strip()
    if not cleaned or cleaned.startswith("/") or cleaned.startswith("~") or "\\" in cleaned or "\x00" in cleaned:
        raise ValueError("Invalid relative path / Недопустимый относительный путь")
    parts = cleaned.split("/")
    for part in parts:
        if not part or part in (".", "..", ".git") or part.startswith(".env"):
            raise ValueError("Forbidden path segment / Запрещённый сегмент пути")
    root_real = Path(os.path.realpath(root_dir))
    cursor = root_real
    for part in parts:
        cursor = cursor / part
        if cursor.is_symlink():
            raise ValueError("Symlinked backlog paths are refused / Симлинки в путях бэклога запрещены")
    resolved = Path(os.path.realpath(cursor))
    if resolved != root_real and root_real not in resolved.parents:
        raise ValueError("Path escapes allowed root / Путь выходит за пределы разрешённой папки")
    if not allow_missing and not cursor.exists():
        return None
    return cursor


def _backlog_lock_path(target_path):
    digest = hashlib.sha256(os.path.realpath(target_path).encode("utf-8")).hexdigest()[:20]
    return Path(tempfile.gettempdir()) / f"switchboard-backlog-{digest}.lock"


def _atomic_write_text(target_path, content):
    encoded = content.encode("utf-8")
    if len(encoded) > BACKLOG_MAX_FILE_BYTES:
        raise ValueError("Backlog file exceeds 512 KiB size limit / Файл бэклога превышает лимит 512 КиБ")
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
        raise ValueError(f"Backlog file too large ({size} bytes) / Файл бэклога слишком большой ({size} байт)")
    return path_obj.read_text(encoding="utf-8", errors="replace")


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

        readiness = None
        if re.search(r"\[ready\]", body_wo_added, re.IGNORECASE):
            readiness = "ready"
        elif re.search(r"\[raw\]", body_wo_added, re.IGNORECASE):
            readiness = "raw"

        effort = None
        if re.search(r"\[light\]", body_wo_added, re.IGNORECASE):
            effort = "light"
        elif re.search(r"\[heavy\]", body_wo_added, re.IGNORECASE):
            effort = "heavy"

        bold = BACKLOG_BOLD_RE.match(body_wo_added)
        if bold:
            title = bold.group(1).strip()
            rest = bold.group(2).strip()
        else:
            split_sep = re.split(r"\s+[—–-]\s+", body_wo_added, maxsplit=1)
            title = re.sub(r"\s*\[(?:ready|raw|light|heavy)\]\s*", " ", split_sep[0], flags=re.IGNORECASE).strip()
            rest = split_sep[1].strip() if len(split_sep) > 1 else ""

        details = re.sub(r"^\s*(?:\[(?:ready|raw|light|heavy)\]\s*)+", "", rest, flags=re.IGNORECASE).strip()
        details = re.sub(r"^[—–-]\s*", "", details).strip()
        details = re.sub(r"\s*\[(?:ready|raw|light|heavy)\]\s*", " ", details, flags=re.IGNORECASE).strip()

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


def _backlog_project_keys(project_dir, project_name, explicit_filter=None):
    if explicit_filter:
        key = _backlog_normalize_key(explicit_filter)
        return {key} if key else set()
    keys = set()
    for raw in (project_name, project_dir.name):
        key = _backlog_normalize_key(raw)
        if key:
            keys.add(key)
    return keys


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
                "error": "Configured backlog hub folder does not exist / Папка центрального хаба не найдена"}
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
            if len(notes) >= BACKLOG_MAX_NOTES:
                break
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
            excerpt = " ".join(excerpt_lines)[:400]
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
                "excerpt": excerpt,
            })
    return notes


def _public_backlog_item(item, source_file=None):
    out = {
        "title": item["title"],
        "details": item["details"],
        "readiness": item["readiness"],
        "effort": item["effort"],
        "added": item["added"],
        "line": item["line"],
    }
    if item.get("section"):
        out["section"] = item["section"]
    if source_file:
        out["file"] = source_file
    return out


def _matches_status_filter(item, status_filter):
    if status_filter == "all":
        return True
    return item.get("readiness") == status_filter


def list_backlog(options, arguments):
    if not backlog_read_available(options):
        raise ValueError("Backlog tools are unavailable in this chat / Инструменты бэклога недоступны в этом чате")
    if arguments.keys() - {"source", "project", "status"}:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    source = arguments.get("source") or "all"
    if source not in ("all", "local", "hub"):
        raise ValueError("Invalid source (expected all, local, or hub) / Недопустимый source")
    status_filter = arguments.get("status") or "all"
    if status_filter not in ("all", "ready", "raw"):
        raise ValueError("Invalid status (expected all, ready, or raw) / Недопустимый status")
    raw_project = arguments.get("project")
    if raw_project is not None:
        raw_project = _sanitize_single_line(raw_project, 120, "project")
    list_all_hub = bool(raw_project and raw_project.lower() == "all")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable / Папка текущего проекта недоступна")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    project_keys = _backlog_project_keys(project_dir, project_name, None if list_all_hub else raw_project)

    result = {
        "untrusted_data": True,
        "project": {"name": project_name, "folder": project_dir.name},
    }

    if source in ("all", "local"):
        local_files = _discover_local_backlogs(project_dir)
        local_items = []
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
                    local_items.append(_public_backlog_item(item, source_file=rel))
        result["local"] = {
            "found": bool(local_files),
            "files": [rel for rel, _ in local_files],
            "open_count": len(local_items),
            "completed_count": completed_count,
            "items": local_items,
        }

    if source in ("all", "hub"):
        hub_info = _hub_config_from_options(options)
        if not hub_info:
            result["hub"] = {
                "configured": False,
                "hint": "Configure a central backlog hub in Switchboard Settings → Advanced → Backlog / Настрой центральный хаб в Switchboard: Настройки → Дополнительно → Бэклог",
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
                    if _matches_status_filter(item, status_filter):
                        hub_items.append(_public_backlog_item(item))
            notes = _scan_hub_inbox_notes(hub_info, project_keys, list_all_hub)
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
                "items": hub_items,
                "pending_inbox_notes": notes,
            }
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
        raise ValueError("Invalid hub inbox folder / Недопустимая папка inbox в хабе")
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
    raise ValueError("Could not allocate a unique inbox note filename / Не удалось создать уникальное имя записки в inbox")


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
        raise ValueError("Backlog writes are unavailable in this role / Запись в бэклог недоступна для этой роли")
    if arguments.keys() - {"title", "details", "status", "effort", "source", "project"}:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    title = _sanitize_single_line(arguments.get("title"), BACKLOG_MAX_TITLE_BYTES, "title")
    details = _sanitize_multi_line(arguments.get("details"), BACKLOG_MAX_DETAILS_BYTES, "details", required=False)
    status = arguments.get("status") or "ready"
    if status not in ("ready", "raw"):
        raise ValueError("Invalid status (expected ready or raw) / Недопустимый status")
    effort = arguments.get("effort")
    if effort is not None and effort not in ("light", "heavy"):
        raise ValueError("Invalid effort (expected light or heavy) / Недопустимый effort")
    source = arguments.get("source") or "auto"
    if source not in ("auto", "local", "hub"):
        raise ValueError("Invalid source (expected auto, local, or hub) / Недопустимый source")
    target_project = arguments.get("project")
    if target_project is not None:
        target_project = _sanitize_single_line(target_project, 120, "project")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable / Папка текущего проекта недоступна")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    section_name = target_project or project_name
    local_files = _discover_local_backlogs(project_dir)
    hub_info = _hub_config_from_options(options)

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
        raise ValueError("Central backlog hub is not configured or unavailable / Центральный хаб бэклога не настроен или недоступен")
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
        raise ValueError("Matched backlog line is out of range / Номер строки бэклога вне диапазона")
    original = lines[line_no - 1]
    updated_line = re.sub(r"^(\s*[-*]\s+)\[ \]", r"\1[x]", original, count=1)
    if updated_line == original:
        raise ValueError("Backlog item is already checked / Задача уже отмечена выполненной")
    if resolution:
        today = datetime.now().strftime("%Y-%m-%d")
        clean_res = " ".join(resolution.split())
        updated_line = f"{updated_line} — done {today}: {clean_res}"
    lines[line_no - 1] = updated_line
    return "\n".join(lines).rstrip("\n") + "\n", updated_line


def close_backlog_item(options, arguments):
    if not backlog_write_available(options):
        raise ValueError("Backlog writes are unavailable in this role / Запись в бэклог недоступна для этой роли")
    if arguments.keys() - {"item", "resolution", "source", "project"}:
        raise ValueError("Unexpected arguments / Недопустимые аргументы")
    query = _sanitize_single_line(arguments.get("item"), BACKLOG_MAX_TITLE_BYTES, "item")
    resolution = _sanitize_multi_line(arguments.get("resolution"), BACKLOG_MAX_DETAILS_BYTES, "resolution", required=False)
    source = arguments.get("source") or "auto"
    if source not in ("auto", "local", "hub"):
        raise ValueError("Invalid source (expected auto, local, or hub) / Недопустимый source")
    target_project = arguments.get("project")
    if target_project is not None:
        target_project = _sanitize_single_line(target_project, 120, "project")

    project_dir = Path(os.path.realpath(options.backlog_project))
    if not project_dir.is_dir():
        raise ValueError("Current project directory is unavailable / Папка текущего проекта недоступна")
    project_name = re.sub(r"[\r\n]+", " ", getattr(options, "backlog_project_name", None) or project_dir.name).strip() or project_dir.name
    section_name = target_project or project_name
    project_keys = _backlog_project_keys(project_dir, project_name, target_project)

    local_matches = []
    if source in ("auto", "local"):
        for rel, path_obj in _discover_local_backlogs(project_dir):
            text = _read_text_bounded(path_obj) or ""
            parsed, _ = _parse_backlog_markdown(text)
            for match in _find_matching_open_items(parsed, query):
                local_matches.append((rel, path_obj, match))

    hub_info = _hub_config_from_options(options)
    hub_matches = []
    if source in ("auto", "hub") and hub_info and hub_info.get("available"):
        backlog_path = hub_info["backlog_path"]
        if backlog_path and backlog_path.is_file():
            text = _read_text_bounded(backlog_path) or ""
            parsed, _ = _parse_backlog_markdown(text)
            hub_matches = _find_matching_open_items(parsed, query, section_keys=project_keys)

    if source == "auto":
        if local_matches and hub_matches:
            raise ValueError("Item matches both local and hub backlogs; pass source='local' or source='hub' / Задача найдена и в локальном, и в центральном бэклоге; укажи source='local' или 'hub'")
        resolved_source = "local" if local_matches else ("hub" if (hub_matches or (hub_info and hub_info.get("available"))) else "local")
    else:
        resolved_source = source

    if resolved_source == "local":
        if not local_matches:
            raise ValueError(f"No open local backlog item matches '{query}' / В локальном бэклоге не найдена открытая задача '{query}'")
        if len(local_matches) > 1:
            titles = "; ".join(m[2]["title"] for m in local_matches[:5])
            raise ValueError(f"Multiple local backlog items match '{query}': {titles} / Найдено несколько задач в локальном бэклоге: {titles}")
        rel, path_obj, matched = local_matches[0]
        with _exclusive_file_lock(_backlog_lock_path(path_obj)):
            current_text = _read_text_bounded(path_obj) or ""
            reparsed, _ = _parse_backlog_markdown(current_text)
            fresh = _find_matching_open_items(reparsed, matched["title"])
            if len(fresh) != 1:
                raise ValueError("Backlog file changed concurrently; retry after calling list_backlog / Файл бэклога изменился; вызови list_backlog и повтори")
            updated_text, closed_line = _mark_line_checked(current_text, fresh[0]["line"], resolution=resolution)
            _atomic_write_text(path_obj, updated_text)
        return {"closed": True, "source": "local", "mode": "direct", "file": rel, "title": matched["title"], "entry": closed_line}

    if not hub_info or not hub_info.get("available"):
        raise ValueError("Central backlog hub is not configured or unavailable / Центральный хаб бэклога не настроен или недоступен")
    if len(hub_matches) > 1:
        titles = "; ".join(m["title"] for m in hub_matches[:5])
        raise ValueError(f"Multiple hub backlog items match '{query}': {titles} / Найдено несколько задач в центральном бэклоге: {titles}")

    mode = _hub_write_mode(hub_info, project_dir)
    matched_title = hub_matches[0]["title"] if hub_matches else query
    if mode == "inbox":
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
            f"# Закрыть задачу в `{hub_info['backlog_file']}`: {matched_title}\n\n"
            f"- **Что изменить:** закрыть/удалить пункт «{matched_title}» в секции `### {section_name}` файла `{hub_info['backlog_file']}` (и закрыть связанную открытую записку в `inbox/`, если пункт ещё не был перенесён).\n"
            f"{res_line}"
            f"- **Откуда:** {chat_ref} (проект `{project_name}`, {today}).\n"
        )
        inbox_dir = hub_info["inbox_path"] / hub_info["name"]
        note_path = _write_unique_inbox_note(inbox_dir, "backlog-close", _backlog_slug(matched_title), note_body)
        rel_note = f"{hub_info['inbox_rel']}/{hub_info['name']}/{note_path.name}"
        return {"closed": True, "source": "hub", "mode": "inbox", "note_file": rel_note, "section": section_name, "title": matched_title}

    if not hub_matches:
        raise ValueError(f"No open hub backlog item matches '{query}' in section '{section_name}' / В центральном бэклоге не найдена открытая задача '{query}'")
    backlog_path = hub_info["backlog_path"]
    with _exclusive_file_lock(_backlog_lock_path(backlog_path)):
        current_text = _read_text_bounded(backlog_path) or ""
        reparsed, _ = _parse_backlog_markdown(current_text)
        fresh = _find_matching_open_items(reparsed, hub_matches[0]["title"], section_keys=project_keys)
        if len(fresh) != 1:
            raise ValueError("Hub backlog file changed concurrently; retry after calling list_backlog / Файл бэклога изменился; вызови list_backlog и повтори")
        updated_text, closed_line = _mark_line_checked(current_text, fresh[0]["line"], resolution=resolution)
        _atomic_write_text(backlog_path, updated_text)
    return {"closed": True, "source": "hub", "mode": "direct", "file": hub_info["backlog_file"], "section": section_name, "title": matched_title, "entry": closed_line}
