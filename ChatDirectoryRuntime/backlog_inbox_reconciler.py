"""Applies the structured notes of `backlog.py` from the hub inbox to the hub backlog file, without a model.

Run by the app itself: `/usr/bin/python3 -I -B backlog_inbox_reconciler.py --hub-dir PATH [--hub-file REL] [--hub-inbox REL] [--approvals-stdin]`.
With `--archive-note FILENAME` it only moves that note to the `done` folder: the user's decision, made in the app.
One JSON report goes to stdout. Exit code 1 means a configuration or file error; a refused note is part of a normal report.

A note is a file that any agent may write, so it is no decision of the user: nothing here makes an item `ready`, adds text to
a `ready` item or touches a `waiting_external` one. A refused note stays in the inbox unchanged.

The one exception is a `ready` decision that the app itself saw the user make. The app passes those on stdin from its ledger, each
bound to the content before and after the change, so a note can only carry out exactly what the user decided.
"""
import sys

sys.dont_write_bytecode = True

import argparse
import hashlib
import importlib.util
import json
import os
import re
import subprocess
import unicodedata
from pathlib import Path


def _sibling(name):
    key = f"_swb_chatdir_{name}"
    existing = sys.modules.get(key)
    if existing is not None:
        return existing
    path = os.path.join(os.path.dirname(os.path.realpath(__file__)), f"{name}.py")
    spec = importlib.util.spec_from_file_location(key, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[key] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        sys.modules.pop(key, None)
        raise
    return module


backlog = _sibling("backlog")

LINT_TIMEOUT = 60
MAX_APPROVALS_BYTES = 4 * 1024 * 1024
PREVIEW_CHARS = 240
MAX_BULLET_BYTES = backlog.BACKLOG_MAX_TITLE_BYTES + backlog.BACKLOG_MAX_DETAILS_BYTES + 256
# Also what `splitlines` takes for a line end: such a character would hide a second line inside a field.
CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f\u2028\u2029]")
HEADING_RE = re.compile(r"^#\s+(добавить|обновить|закрыть|add|update|close)\b", re.IGNORECASE)
HEADING_FILE_RE = re.compile(r"^[^:`]*`([^`]*)`")
ACTIONS = {"добавить": "add", "add": "add", "обновить": "update", "update": "update", "закрыть": "close", "close": "close"}
FIELD_RE = re.compile(r"^- \*\*(.+?):\*\*\s*(.*)$")
ADD_BULLET_RE = re.compile(r"^\s+- `(- \[ \] .+)`\s*$")
STATUS_RE = re.compile(r"`\[([a-z_]+)\]`")
TITLE_RE = re.compile(r"«(.+)»")
CHANGE, STATUS, DETAILS, RESOLUTION, CHECK = "Что изменить", "Новый статус", "Добавить в описание", "Итог / проверка", "Проверка (`content_hash` на момент записи)"
FIELDS = {
    "add": {CHANGE, "Откуда"},
    "update": {CHANGE, STATUS, DETAILS, "Hub processor", CHECK, "Откуда"},
    "close": {CHANGE, RESOLUTION, CHECK, "Откуда"},
}


class Refusal(Exception):
    """A note that stays in the inbox. `detail` never quotes the note."""
    def __init__(self, reason, detail):
        super().__init__(detail)
        self.reason = reason
        self.detail = detail


def _preview(text):
    """The start of the note's text on one line, without control characters and secrets. It is redacted before it is cut, so no cut secret is left."""
    body = backlog._parse_frontmatter(text)[1].strip() or text
    # The category `C*` also has the characters that reverse or hide text.
    visible = "".join(" " if unicodedata.category(char).startswith("C") else char for char in body[:PREVIEW_CHARS * 20])
    return backlog._one_line(_sibling("_common").redact_text(visible), PREVIEW_CHARS)


def _single_line(raw, max_bytes, field):
    try:
        return backlog._sanitize_single_line(raw, max_bytes, field)
    except ValueError:
        raise Refusal("invalid_payload", f"Invalid {field}") from None


def _plain(raw, field):
    """Text for the end of an item's line. Repeated, because removing one tag can leave another: `[[ready]]`."""
    text = " ".join(_single_line(raw, backlog.BACKLOG_MAX_DETAILS_BYTES, field).split())
    while True:
        cleaned = backlog.BACKLOG_ANY_TAG_RE.sub(r"\1", backlog.BACKLOG_ADDED_RE.sub(r"\1", text))
        if cleaned == text:
            return text
        text = cleaned


def parse_note(text, hub_file):
    """The requested change, or a `Refusal`. Every line must be known, so no instruction is dropped silently."""
    meta, body = backlog._parse_frontmatter(text)
    if (meta.get("mode") or "").lower() != "send":
        raise Refusal("unsupported_mode", "Only mode: send is supported")
    if "<!--" in text or "-->" in text:
        raise Refusal("invalid_payload", "HTML comments are refused")
    if CONTROL_RE.search(text.replace("\r\n", "\n")):
        raise Refusal("invalid_payload", "Control characters are refused")

    lines = [line.rstrip() for line in body.splitlines() if line.strip()]
    heading = HEADING_RE.match(lines[0]) if lines else None
    if not heading:
        raise Refusal("unstructured", "The heading is not an add, update or close request")
    action = ACTIONS[heading.group(1).lower()]
    heading_text = lines[0].lstrip("#").strip()
    named_file = HEADING_FILE_RE.match(heading_text)
    if named_file and named_file.group(1) != hub_file:
        raise Refusal("unmatched", "The note is about another file")

    fields, bullets = {}, []
    for line in lines[1:]:
        field, bullet = FIELD_RE.match(line), ADD_BULLET_RE.match(line)
        if field and field.group(1) not in FIELDS[action]:
            raise Refusal("unstructured", "The note has an unknown field")
        if field and field.group(1) not in fields:
            fields[field.group(1)] = field.group(2)
        elif bullet and action == "add":
            bullets.append(bullet.group(1))
        else:
            raise Refusal("invalid_payload" if fields else "unstructured", "The note has a repeated field or a line outside of its fields")

    change = fields.get(CHANGE, "")
    sections = list(backlog.BACKLOG_NOTE_SECTION_RE.finditer(change))
    if not sections:
        raise Refusal("unstructured", "The note names no target section")
    if len(sections) > 1:
        raise Refusal("ambiguous", "The note names several sections")
    note = {"action": action, "from": meta.get("from", ""), "section": _single_line(sections[0].group(1), 120, "section")}

    target = backlog.BACKLOG_NOTE_TARGET_RE.match(heading_text)
    titles = [target.group(1)] if target else []
    if action == "add":
        if len(bullets) != 1:
            raise Refusal("invalid_payload" if bullets else "unstructured", "The note must have exactly one backlog line")
        note["bullet"] = _single_line(bullets[0], MAX_BULLET_BYTES, "bullet")
        titles.append(_parse_line(note["bullet"])["title"])
    else:
        quoted = TITLE_RE.search(change[:sections[0].start()])
        titles += [quoted.group(1)] if quoted else []
    if not titles:
        raise Refusal("unstructured", "The note names no item")
    titles = [_single_line(title, backlog.BACKLOG_MAX_QUERY_BYTES, "title") for title in titles]
    if len({backlog._fold(backlog._strip_tags(title)) for title in titles}) > 1:
        raise Refusal("invalid_payload", "The heading and the text name different items")
    note["title"] = titles[-1]

    if CHECK in fields:
        note["hash"] = fields[CHECK].strip().strip("`")
        if not backlog.BACKLOG_HASH_RE.fullmatch(note["hash"]):
            raise Refusal("invalid_payload", "Invalid content_hash")
    if STATUS in fields:
        status = STATUS_RE.fullmatch(fields[STATUS].strip())
        if not status or status.group(1) not in backlog.BACKLOG_OPEN_STATUSES:
            raise Refusal("invalid_payload", "Invalid status")
        note["status"] = status.group(1)
    if DETAILS in fields:
        note["details"] = _plain(fields[DETAILS], "details")
    if RESOLUTION in fields:
        note["resolution"] = _plain(fields[RESOLUTION], "resolution")
    if action == "update" and not note.get("status") and not note.get("details"):
        raise Refusal("unstructured", "The note changes nothing")
    return note


def _parse_line(line):
    items, sections = backlog._parse_backlog_markdown(line)
    if len(items) != 1 or sections or len(line.splitlines()) != 1:
        raise Refusal("invalid_payload", "The result is not exactly one backlog item")
    return items[0]


def _find_section(text, name):
    """`(aliases, line of the heading, line after the section)` of the only `###` heading with this name."""
    key = backlog._backlog_normalize_key(name)
    lines = text.splitlines()
    headings = [(number, match) for number, match in ((number, backlog.BACKLOG_HEADING_RE.match(line)) for number, line in enumerate(lines, start=1)) if match]
    found = []
    for index, (number, match) in enumerate(headings):
        aliases = backlog._section_aliases(match.group(2))
        if len(match.group(1)) == 3 and key in aliases:
            found.append((aliases, number, headings[index + 1][0] if index + 1 < len(headings) else len(lines) + 1))
    if len(found) != 1:
        raise Refusal("ambiguous" if found else "unmatched", "Several sections have this name" if found else "The section does not exist")
    return found[0]


def _replace_line(text, number, entry):
    """Only this line changes; every line keeps its ending."""
    lines = text.splitlines(keepends=True)
    original = lines[number - 1]
    lines[number - 1] = entry + original[len(original.splitlines()[0]):]
    return "".join(lines)


def _insert_line(text, bullet, section):
    """The place comes from `backlog.py`; its text does not, because it rewrites the line endings of the whole file."""
    lines = text.splitlines(keepends=True)
    placed = backlog._insert_bullet_into_section(text, bullet, section_name=section).splitlines()
    at = next((index for index, line in enumerate(lines) if line.splitlines()[0] != placed[index]), len(lines))
    ending = "\r\n" if "\r\n" in text else "\n"
    if at and not lines[at - 1].endswith(("\n", "\r")):
        lines[at - 1] += ending
    return "".join(lines[:at] + [bullet + ending] + lines[at:])


def parse_approvals(raw):
    """The user's `ready` decisions: a JSON list of `{section, title, content_hash, applied_hash}`; `applied_hash` is null when the content stays."""
    if len(raw) > MAX_APPROVALS_BYTES:
        raise ValueError("Too many approvals")
    approvals = json.loads(raw)
    if not isinstance(approvals, list):
        raise ValueError("Invalid approvals")
    for entry in approvals:
        if not isinstance(entry, dict) or not all(isinstance(entry.get(key), str) for key in ("section", "title", "content_hash")) \
                or not isinstance(entry.get("applied_hash"), (str, type(None))):
            raise ValueError("Invalid approvals")
    return approvals


def _is_approved(approvals, aliases, item, updated):
    before, after = (backlog.compute_content_hash(state["title"], state["details"]) for state in (item, updated))
    return any(backlog._backlog_normalize_key(entry["section"]) in aliases and backlog._fold(entry["title"]) == backlog._fold(item["title"])
               and entry["content_hash"] == before and (entry.get("applied_hash") or before) == after for entry in approvals)


def apply_note(text, note, hub_name, approvals=()):
    """The backlog text after the note, or a `Refusal`."""
    aliases, start, end = _find_section(text, note["section"])
    sender = backlog._backlog_normalize_key(note["from"])
    if note["from"] and sender != backlog._backlog_normalize_key(hub_name) and sender not in aliases:
        raise Refusal("cross_section_refused", "The sender may change only its own section")
    title = backlog._fold(note["title"])
    named = [item for item in backlog._parse_backlog_markdown(text)[0] if start < item["line"] < end and backlog._fold(item["title"]) == title]
    matches, closed = [item for item in named if not item["checked"]], [item for item in named if item["checked"]]

    if note["action"] == "add":
        bullet = note["bullet"]
        if any(tag.group(1).lower() == "ready" for tag in backlog.BACKLOG_STATUS_TAG_RE.finditer(bullet)):
            raise Refusal("promotion_refused", "Only the user can make an item ready")
        if any(text.splitlines()[item["line"] - 1] == bullet for item in matches):
            return text
        if matches:
            raise Refusal("ambiguous", "An open item already has this title")
        return _insert_line(text, bullet, note["section"])

    if not matches and closed:
        if note["action"] == "update":
            raise Refusal("target_already_closed", "The item is already closed")
        if len(closed) > 1:
            raise Refusal("ambiguous", "Several closed items have this title")
        note["already_closed"] = True
        return text
    if len(matches) != 1:
        raise Refusal("ambiguous" if matches else "unmatched", "Several open items have this title" if matches else "No open item has this title")
    item = matches[0]
    if item["readiness"] == "waiting_external":
        raise Refusal("waiting_external_refused", "The item waits for an external event")
    line = text.splitlines()[item["line"] - 1]
    status, details, approved = note.get("status"), note.get("details"), False
    if note["action"] == "update":
        # The note was applied before, but the run ended before the note was moved.
        if details and backlog._fold(details) in backlog._fold(item["details"]):
            details = None
        entry = backlog._updated_line(line, status, details)
        updated = _parse_line(entry)
        approved = updated["readiness"] == "ready" and _is_approved(approvals, aliases, item, updated)
    if status == "ready" and not approved:
        raise Refusal("promotion_refused", "Only the user can make an item ready")
    try:
        backlog._check_update(item, status, note.get("hash"), allow_promotion=approved)
    except backlog.BacklogUpdateError as error:
        raise Refusal("hash_conflict" if error.code == "conflict" else error.code, "The item changed after the note was written") from None

    if note["action"] == "close":
        entry = backlog._mark_line_checked(line, 1, resolution=note.get("resolution"))[1]
        if not _parse_line(entry)["checked"]:
            raise Refusal("invalid_payload", "The item would stay open")
        return _replace_line(text, item["line"], entry)

    if updated["readiness"] == "ready" and not approved:
        raise Refusal("promotion_refused", "Only the user can change what a ready item asks for")
    if (updated["title"], updated["effort"], updated["added"], updated["checked"]) != (item["title"], item["effort"], item["added"], False):
        raise Refusal("invalid_payload", "The note would change more than the status and the details")
    return _replace_line(text, item["line"], entry)


def run_lint(hub_dir):
    """`(ran, error)` of the hub's own check; no error when it passed or does not exist."""
    try:
        script = backlog._backlog_safe_child(hub_dir, "scripts/wiki_lint.py")
    except ValueError:
        return False, None
    if script is None or not script.is_file():
        return False, None
    try:
        done = subprocess.run([sys.executable, "-I", "-B", str(script)], cwd=str(hub_dir), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=LINT_TIMEOUT, env={"PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"})
    except (OSError, subprocess.TimeoutExpired) as error:
        return True, type(error).__name__
    output = " ".join(done.stdout.decode("utf-8", errors="replace").split())
    return True, None if done.returncode == 0 else (output[:500] or f"exit code {done.returncode}")


def _move_exclusive(source, folder):
    """Never replaces a file: a hard link fails when the name is taken."""
    for number in range(1, 1000):
        target = folder / (source.name if number == 1 else f"{source.stem}-{number}{source.suffix}")
        try:
            os.link(source, target)
        except FileExistsError:
            continue
        os.unlink(source)
        return target
    raise OSError("No free name in the done folder")


def _move_all(notes, done_dir):
    """Moves every note or none."""
    done_dir.mkdir(exist_ok=True)
    moved = []
    try:
        for path in notes:
            moved.append((path, _move_exclusive(path, done_dir)))
    except OSError:
        for path, target in moved:
            os.rename(target, path)
        raise
    return [target.name for _, target in moved]


def reconcile(hub_dir, hub_file, hub_inbox, hub_name=None, approvals=()):
    hub_dir = Path(os.path.realpath(hub_dir))
    if not hub_dir.is_dir():
        raise ValueError("The hub folder does not exist")
    hub_name = hub_name or hub_dir.name
    if "/" in hub_name:
        raise ValueError("Invalid hub name")
    backlog_path = backlog._backlog_safe_child(hub_dir, hub_file, allow_missing=True)
    inbox = backlog._backlog_safe_child(hub_dir, f"{hub_inbox}/{hub_name}", allow_missing=True)
    done_dir = backlog._backlog_safe_child(hub_dir, f"{hub_inbox}/done", allow_missing=True)
    report = {"applied": [], "unprocessable": [], "promotion_requested": [], "lint_ran": False, "lint_ok": True, "changed": False,
              "provenance": "fileTag", "backlog_mtime_ns": None, "backlog_sha256": None}
    if not inbox.is_dir():
        return report

    previews = {}

    def refuse(name, refusal, title=None):
        entry = {"file": name, "reason": refusal.reason, "detail": refusal.detail, "preview": previews.get(name, "")}
        if title:
            entry["title"] = backlog._one_line(title, backlog.BACKLOG_MAX_TITLE_BYTES)
        report["promotion_requested" if refusal.reason == "promotion_refused" else "unprocessable"].append(entry)

    with backlog._exclusive_file_lock(backlog._backlog_lock_path(backlog_path)):
        original = backlog._read_text_bounded(backlog_path)
        if original is None:
            raise ValueError("The hub backlog file does not exist")
        if original.encode("utf-8") != backlog_path.read_bytes():
            raise ValueError("The hub backlog file is not valid UTF-8")
        text, accepted = original, []
        for path in sorted(inbox.iterdir()):
            if path.name.startswith(".") or path.suffix.lower() != ".md" or path.is_symlink() or not path.is_file():
                continue
            note = {}
            try:
                try:
                    raw = backlog._read_text_bounded(path)
                except (ValueError, OSError):
                    raise Refusal("invalid_payload", "The note cannot be read") from None
                if raw is None or (backlog._parse_frontmatter(raw)[0].get("status") or "open").lower() != "open":
                    continue
                previews[path.name] = _preview(raw)
                note = parse_note(raw, hub_file)
                text = apply_note(text, note, hub_name, approvals)
                accepted.append((path, note))
            except Refusal as refusal:
                refuse(path.name, refusal, note.get("title"))

        if text != original:
            backlog._atomic_write_text(backlog_path, text)

        def roll_back():
            if text == original:
                return
            # Somebody who edits the file without the lock must not lose the edit.
            if backlog._read_text_bounded(backlog_path) != text:
                raise ValueError("The hub backlog file changed during the check; it was not rolled back")
            backlog._atomic_write_text(backlog_path, original)

        if text != original:
            report["lint_ran"], error = run_lint(hub_dir)
            if error:
                roll_back()
                report.update(lint_ok=False, lint_error=error)
                for path, note in accepted:
                    refuse(path.name, Refusal("lint_failed", "The check of the hub failed; the change was rolled back"), note["title"])
                accepted = []
        if accepted:
            try:
                names = _move_all([path for path, _ in accepted], done_dir)
            except OSError:
                roll_back()
                raise
            report["changed"] = text != original
            report["applied"] = [{"file": path.name, "done_file": name, "action": note["action"], "section": note["section"],
                                  "title": backlog._one_line(note["title"], backlog.BACKLOG_MAX_TITLE_BYTES),
                                  **({"already_closed": True} if note.get("already_closed") else {})}
                                 for (path, note), name in zip(accepted, names)]
        # Time before content: an edit in between gives a pair that matches no later state of the file.
        report["backlog_mtime_ns"] = backlog_path.stat().st_mtime_ns
        report["backlog_sha256"] = hashlib.sha256(backlog_path.read_bytes()).hexdigest()
    return report


def archive_note(hub_dir, hub_file, hub_inbox, hub_name, name):
    """Moves one note of the hub's own inbox to the `done` folder; the backlog file stays as it is."""
    if (name != os.path.basename(name) or "\\" in name or ".." in name or name.startswith(".") or not name.lower().endswith(".md")
            or any(unicodedata.category(char) == "Cc" for char in name)):
        raise ValueError("Invalid note file name")
    hub_dir = Path(os.path.realpath(hub_dir))
    if not hub_dir.is_dir():
        raise ValueError("The hub folder does not exist")
    hub_name = hub_name or hub_dir.name
    if "/" in hub_name:
        raise ValueError("Invalid hub name")
    backlog_path = backlog._backlog_safe_child(hub_dir, hub_file, allow_missing=True)
    inbox = backlog._backlog_safe_child(hub_dir, f"{hub_inbox}/{hub_name}", allow_missing=True)
    done_dir = backlog._backlog_safe_child(hub_dir, f"{hub_inbox}/done", allow_missing=True)
    # The lock of `reconcile`, which must not see the note move.
    with backlog._exclusive_file_lock(backlog._backlog_lock_path(backlog_path)):
        source = inbox / name
        if source.is_symlink() or not source.is_file():
            raise ValueError("The note does not exist")
        return {"archived": True, "file": name, "done_file": _move_all([source], done_dir)[0]}


def main(argv=None):
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument("--hub-dir", required=True)
    parser.add_argument("--hub-file", default="wiki/backlog.md")
    parser.add_argument("--hub-inbox", default="inbox")
    parser.add_argument("--hub-name")
    parser.add_argument("--approvals-stdin", action="store_true", help="read the user's ready decisions as JSON from stdin")
    parser.add_argument("--archive-note", metavar="FILENAME")
    args = parser.parse_args(argv)
    try:
        hub = (args.hub_dir, args.hub_file, args.hub_inbox, args.hub_name)
        if args.archive_note is not None:
            report = archive_note(*hub, args.archive_note)
        else:
            approvals = parse_approvals(sys.stdin.buffer.read(MAX_APPROVALS_BYTES + 1)) if args.approvals_stdin else ()
            report = reconcile(*hub, approvals)
    except (ValueError, OSError, RuntimeError) as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 1
    print(json.dumps(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
