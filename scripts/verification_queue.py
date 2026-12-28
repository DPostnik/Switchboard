#!/usr/bin/env python3
"""Persistent verification scheduling. No commands from task data are executed.

A runner receives (batch, check, log_path) and returns an exit code. It must
verify/materialize batch['snapshot_id'] before executing allowlisted checks.
"""
import argparse
import contextlib
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import time
import uuid

KINDS = frozenset(('build', 'native-tests', 'web-build', 'web-tests', 'verification-tests'))
TERMINAL = frozenset(('verified', 'published', 'failed', 'cancelled', 'interrupted', 'blocked', 'conflict'))
REBINDABLE_TERMINAL = TERMINAL - frozenset(('verified', 'published'))
SLOT_STAGES = frozenset(('reserved', 'preparing', 'building', 'fixing', 'awaiting_install', 'awaiting_restart', 'publishing'))
REBIND_TARGET_STAGES = frozenset(('preparing', 'building', 'fixing', 'awaiting_install'))
_REBIND_COMPATIBLE_BATCH_STATUSES = {
    'preparing': frozenset(('planned',)),
    'building': frozenset(('planned', 'running')),
    'fixing': frozenset(('failed', 'conflict', 'interrupted', 'blocked')),
    'awaiting_install': frozenset(('awaiting_live',)),
}
INSTALL_LEASE_LIMIT_SECONDS = 15 * 60
DEFAULT_PRUNE_KEEP_RECENT = 20
DEFAULT_PRUNE_MAX_AGE_DAYS = 7.0
ORPHAN_BATCH_GRACE_SECONDS = 3600.0
# Time to install the batch that was just published; only the newest one can still be installed.
RECENT_PUBLISHED_PROTECT_SECONDS = 15 * 60
STAGE_TTL_SECONDS = {
    'reserved': 3 * 60,
    'preparing': 10 * 60,
    'building': None,
    'fixing': 10 * 60,
    'awaiting_install': 10 * 60,
    'awaiting_restart': INSTALL_LEASE_LIMIT_SECONDS,
    'publishing': 10 * 60,
}
BUSY_RESERVED_TTL_SECONDS = 5 * 60
BUSY_HARD_CAP_SECONDS = 30 * 60
MAX_WAITLIST_ATTEMPTS = 2
MAX_CONSECUTIVE_FAILURES = 2
HOST_DIRECTIVES_MAX_BYTES = 256 * 1024
HOST_DIRECTIVES_FRESH_SECONDS = 120
REQUESTER_KEYS = ('antigravityConversation', 'claudeSession', 'codexThread')
REQUESTER_ENV = (
    ('ANTIGRAVITY_CONVERSATION_ID', 'antigravityConversation'),
    ('CLAUDE_CODE_SESSION_ID', 'claudeSession'),
    ('CODEX_THREAD_ID', 'codexThread'),
)


def normalize_requester(requester):
    """Return a canonical dict with only supported session keys, or None when empty."""
    if not isinstance(requester, dict):
        return None
    cleaned = {}
    for key in REQUESTER_KEYS:
        value = requester.get(key)
        if isinstance(value, str):
            value = value.strip()
            if value and len(value) <= 128 and '\x00' not in value:
                cleaned[key] = value
    return cleaned or None


def requester_key(requester):
    norm = normalize_requester(requester)
    return canonical(norm) if norm else None


def streak_key(requester):
    return requester_key(requester) or 'manual'


def capture_requester(environ=None):
    env = os.environ if environ is None else environ
    raw = {}
    for env_key, key in REQUESTER_ENV:
        value = env.get(env_key)
        if isinstance(value, str) and value.strip():
            raw[key] = value.strip()
    return normalize_requester(raw)


def pid_is_alive(pid):
    """Check process liveness via libproc (works under the external sandbox where `ps` is refused)."""
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
        buf = ctypes.create_string_buffer(4096)
        return libproc.proc_pidpath(pid, buf, len(buf)) > 0
    except OSError:
        return False


def read_host_directives(state_dir, now=None, pid_alive=None):
    """Read Switchboard App's outbound host-directives.json safely. Returns None if absent or invalid."""
    now = time.time() if now is None else float(now)
    path = Path(state_dir) / 'host-directives.json'
    try:
        st = os.lstat(path)
        if not os.path.isfile(path) or os.path.islink(path) or st.st_size > HOST_DIRECTIVES_MAX_BYTES:
            return None
        data = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError, UnicodeDecodeError):
        return None
    if not isinstance(data, dict) or data.get('schemaVersion') != 1:
        return None
    pid = data.get('appPid')
    alive_at = data.get('observerAliveAt')
    check_pid = pid_is_alive if pid_alive is None else pid_alive
    fresh = isinstance(alive_at, (int, float)) and abs(now - float(alive_at)) <= HOST_DIRECTIVES_FRESH_SECONDS
    app_alive = bool(isinstance(pid, int) and fresh and check_pid(pid))
    result = dict(data)
    result['_app_alive'] = app_alive
    result['_observer_active'] = app_alive and data.get('supportsQueueWake') is True
    result['_restart_pending'] = app_alive and data.get('restartPending') is True
    return result


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=True)


def normalize_checks(checks):
    result = {}
    for item in checks:
        if not isinstance(item, dict) or set(item) - {'kind', 'filters'}:
            raise ValueError('Invalid check fields')
        kind = item.get('kind')
        filters = item.get('filters', [])
        if kind not in KINDS or not isinstance(filters, list) or any(not isinstance(f, str) or not f or '\x00' in f for f in filters):
            raise ValueError('Invalid check kind or filters')
        if filters and kind not in ('native-tests', 'web-tests'):
            raise ValueError('Only test checks accept filters')
        # An unfiltered check subsumes filtered checks of the same kind.
        previous = result.get(kind)
        result[kind] = [] if not filters or previous == [] else sorted(set((previous or []) + filters))
    if not result:
        raise ValueError('At least one check is required')
    return [{'kind': k, 'filters': result[k]} for k in sorted(result, key=lambda k: (k != 'build', k))]


def canonical_snapshot_tasks(tasks):
    """Collapse exact patch aliases and rewrite dependency edges in stable order.

    Equivalence requires the same pinned base, patch bytes digest and canonical
    dependencies. Checks remain attached to every request, outside this input list.
    """
    aliases, identities, canonical_tasks = {}, {}, []
    for task in tasks:
        dependencies = task.get('dependencies', [])
        if any(dep not in aliases for dep in dependencies):
            raise ValueError('Missing or unordered snapshot dependency for ' + task['id'])
        canonical_dependencies = sorted(set(aliases[dep] for dep in dependencies))
        patch_identity = task.get('patch_digest')
        # Bare queue clients may supply only a snapshot identity. Never infer
        # patch equivalence without an explicit content digest.
        identity = canonical([task.get('base'), patch_identity or task['id'], canonical_dependencies])
        representative = identities.get(identity)
        if representative is None:
            representative = task['id']
            identities[identity] = representative
            item = dict(task, dependencies=canonical_dependencies)
            canonical_tasks.append(item)
        aliases[task['id']] = representative
    return canonical_tasks, aliases


class VerificationDeferred(RuntimeError):
    """No verification was launched because host capacity is unavailable."""


class VerificationConflict(RuntimeError):
    """Combined task patches cannot produce an isolated verification snapshot."""


class SlotDisplaced(RuntimeError):
    """This holder was displaced by expiry takeover, force release, or host directive."""

    def __init__(self, details):
        super().__init__(details.get('reason', 'release slot displaced'))
        self.details = details


class CancelRefused(ValueError):
    """The cancel target is unknown, running or already published. Nothing was changed."""

    def __init__(self, details):
        super().__init__(details['reason'])
        self.details = details


class VerificationQueue:
    def __init__(self, state_dir):
        self.root = Path(state_dir).resolve()
        self.root.mkdir(parents=True, exist_ok=True)
        (self.root / 'logs').mkdir(exist_ok=True)
        self.db = sqlite3.connect(self.root / 'queue.sqlite3', timeout=30, isolation_level=None)
        self.db.row_factory = sqlite3.Row
        self.db.executescript('''
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS tasks (
              id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, spec TEXT NOT NULL,
              status TEXT NOT NULL, batch_id TEXT, created REAL NOT NULL, detail TEXT);
            CREATE TABLE IF NOT EXISTS batches (
              id TEXT PRIMARY KEY, spec TEXT NOT NULL, status TEXT NOT NULL,
              created REAL NOT NULL, detail TEXT);
            CREATE TABLE IF NOT EXISTS state_times (entity TEXT PRIMARY KEY, updated REAL, started REAL, finished REAL);
            CREATE TRIGGER IF NOT EXISTS task_insert AFTER INSERT ON tasks BEGIN
              INSERT OR REPLACE INTO state_times(entity,updated) VALUES ('task:' || NEW.id,NEW.created);
            END;
            CREATE TRIGGER IF NOT EXISTS task_update AFTER UPDATE ON tasks BEGIN
              UPDATE state_times SET updated=(julianday('now')-2440587.5)*86400 WHERE entity='task:' || NEW.id;
            END;
            CREATE TRIGGER IF NOT EXISTS batch_insert AFTER INSERT ON batches BEGIN
              INSERT OR REPLACE INTO state_times(entity,updated) VALUES ('batch:' || NEW.id,NEW.created);
            END;
            CREATE TRIGGER IF NOT EXISTS batch_update AFTER UPDATE ON batches BEGIN
              UPDATE state_times SET updated=(julianday('now')-2440587.5)*86400,
                started=CASE WHEN NEW.status='running' THEN (julianday('now')-2440587.5)*86400 ELSE started END,
                finished=CASE WHEN NEW.status NOT IN ('planned','running') THEN (julianday('now')-2440587.5)*86400 ELSE finished END
                WHERE entity='batch:' || NEW.id;
            END;
            CREATE TABLE IF NOT EXISTS results (identity TEXT PRIMARY KEY, batch_id TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS lease (
              singleton INTEGER PRIMARY KEY CHECK(singleton=1), owner TEXT, pid INTEGER, started REAL);
            CREATE TABLE IF NOT EXISTS install_lease (
              singleton INTEGER PRIMARY KEY CHECK(singleton=1), batch_id TEXT NOT NULL,
              installed_at REAL NOT NULL, displaced TEXT);
            CREATE TABLE IF NOT EXISTS queue_meta (
              singleton INTEGER PRIMARY KEY CHECK(singleton=1),
              slot_generation INTEGER NOT NULL DEFAULT 1);
            INSERT OR IGNORE INTO queue_meta VALUES (1, 1);
            CREATE TABLE IF NOT EXISTS task_requesters (
              task_id TEXT PRIMARY KEY, requester TEXT);
            CREATE TABLE IF NOT EXISTS publications (
              task_id TEXT PRIMARY KEY, commit_id TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS release_slot (
              singleton INTEGER PRIMARY KEY CHECK(singleton=1),
              slot_id TEXT NOT NULL, generation INTEGER NOT NULL,
              holder_requester TEXT, holder_title TEXT NOT NULL,
              batch_id TEXT, reserved_entry_id TEXT, stage TEXT NOT NULL,
              acquired_at REAL NOT NULL, stage_updated_at REAL NOT NULL,
              expires_at REAL, displaced TEXT);
            CREATE TABLE IF NOT EXISTS waitlist (
              id TEXT PRIMARY KEY, kind TEXT NOT NULL,
              requester TEXT NOT NULL, requester_key TEXT NOT NULL,
              title TEXT NOT NULL, queued_at REAL NOT NULL,
              attempts INTEGER NOT NULL DEFAULT 0,
              status TEXT NOT NULL DEFAULT 'waiting',
              UNIQUE(kind, requester_key));
            CREATE TABLE IF NOT EXISTS failure_streaks (
              requester_key TEXT NOT NULL, base TEXT NOT NULL,
              consecutive_failures INTEGER NOT NULL DEFAULT 0,
              last_batch_id TEXT, updated_at REAL NOT NULL,
              PRIMARY KEY (requester_key, base));
        ''')
        self._migrate_if_needed()

    def _migrate_if_needed(self):
        version = self.db.execute('PRAGMA user_version').fetchone()[0]
        if version >= 2:
            return
        now = time.time()
        with self.transaction():
            version = self.db.execute('PRAGMA user_version').fetchone()[0]
            if version >= 2:
                return
            existing = self.db.execute('SELECT 1 FROM release_slot WHERE singleton=1').fetchone()
            if existing is None:
                self._synthesize_slot_from_v1_tx(now)
            self.db.execute('PRAGMA user_version = 2')

    def _synthesize_slot_from_v1_tx(self, now):
        """When upgrading a live v0/v1 DB mid-cycle, synthesize release_slot from in-flight state."""
        lease = self.install_lease(now)
        if lease and lease['active']:
            gen = self._bump_generation_tx()
            title = lease['tasks'][0]['title'] if lease['tasks'] else lease['batch_id']
            self.db.execute(
                'INSERT INTO release_slot VALUES (1,?,?,?,?,?,?,?,?,?,?,?)',
                (uuid.uuid4().hex, gen, None, title, lease['batch_id'], None,
                 'awaiting_restart', lease['installed_at'], lease['installed_at'],
                 lease['installed_at'] + INSTALL_LEASE_LIMIT_SECONDS, None),
            )
            return
        for status_name, stage_name, ttl in (
            ('running', 'building', None),
            ('awaiting_live', 'awaiting_install', STAGE_TTL_SECONDS['awaiting_install']),
        ):
            for row in self.db.execute('SELECT * FROM batches WHERE status=? ORDER BY created DESC', (status_name,)):
                batch = self._record(row)
                if batch['spec'].get('needs_live'):
                    gen = self._bump_generation_tx()
                    task_ids = batch['spec'].get('task_ids') or []
                    first_task = self.status(task_ids[0]) if task_ids else None
                    title = (first_task['spec'].get('title') or first_task['id']) if first_task else batch['id']
                    self.db.execute(
                        'INSERT INTO release_slot VALUES (1,?,?,?,?,?,?,?,?,?,?,?)',
                        (uuid.uuid4().hex, gen, None, title, batch['id'], None,
                         stage_name, batch['created'], now, (now + ttl) if ttl is not None else None, None),
                    )
                    return

    def _generation_tx(self):
        row = self.db.execute('SELECT slot_generation FROM queue_meta WHERE singleton=1').fetchone()
        return int(row['slot_generation']) if row else 1

    def _bump_generation_tx(self):
        gen = self._generation_tx() + 1
        self.db.execute('INSERT OR REPLACE INTO queue_meta VALUES (1, ?)', (gen,))
        return gen

    def _slot_row_to_dict(self, row, now):
        if row is None:
            return None
        expires_at = row['expires_at']
        expired = bool(expires_at is not None and now >= expires_at)
        return dict(
            slot_id=row['slot_id'],
            generation=row['generation'],
            holder_requester=json.loads(row['holder_requester']) if row['holder_requester'] else None,
            holder_title=row['holder_title'],
            batch_id=row['batch_id'],
            reserved_entry_id=row['reserved_entry_id'],
            stage=row['stage'],
            acquired_at=row['acquired_at'],
            stage_updated_at=row['stage_updated_at'],
            expires_at=expires_at,
            expired=expired,
            displaced=json.loads(row['displaced']) if row['displaced'] else None,
        )

    def release_slot(self, now=None):
        now = time.time() if now is None else float(now)
        row = self.db.execute('SELECT * FROM release_slot WHERE singleton=1').fetchone()
        return self._slot_row_to_dict(row, now)

    def waitlist(self, kind=None):
        if kind is not None:
            rows = self.db.execute('SELECT * FROM waitlist WHERE kind=? ORDER BY queued_at, id', (kind,)).fetchall()
        else:
            rows = self.db.execute('SELECT * FROM waitlist ORDER BY queued_at, id').fetchall()
        return [
            dict(
                id=r['id'],
                kind=r['kind'],
                requester=json.loads(r['requester']),
                title=r['title'],
                queued_at=r['queued_at'],
                attempts=r['attempts'],
                status=r['status'],
            )
            for r in rows
        ]

    def task_requester(self, task_id):
        row = self.db.execute('SELECT requester FROM task_requesters WHERE task_id=?', (task_id,)).fetchone()
        return json.loads(row['requester']) if (row and row['requester']) else None

    def _same_owner(self, slot, requester):
        if slot is None:
            return False
        slot_key = requester_key(slot['holder_requester'])
        caller_key = requester_key(requester)
        return slot_key == caller_key

    def _reserve_next_tx(self, now, preferred_entry_id=None):
        head = None
        if preferred_entry_id:
            head = self.db.execute(
                "SELECT * FROM waitlist WHERE id=? AND kind='live' AND status='waiting'",
                (preferred_entry_id,),
            ).fetchone()
        if head is None:
            head = self.db.execute(
                "SELECT * FROM waitlist WHERE kind='live' AND status='waiting' ORDER BY queued_at, id LIMIT 1"
            ).fetchone()
        if head is None:
            return None
        gen = self._bump_generation_tx()
        slot_id = str(uuid.uuid4())
        self.db.execute(
            'INSERT OR REPLACE INTO release_slot VALUES (1,?,?,?,?,?,?,?,?,?,?,?)',
            (slot_id, gen, head['requester'], head['title'], None, head['id'],
             'reserved', now, now, now + STAGE_TTL_SECONDS['reserved'], None),
        )
        return self._slot_row_to_dict(self.db.execute('SELECT * FROM release_slot WHERE singleton=1').fetchone(), now)

    def _displace_slot_tx(self, reason, displaced_by, now, reserve_next=True, preferred_entry_id=None,
                          keep_install_lease=False):
        row = self.db.execute('SELECT * FROM release_slot WHERE singleton=1').fetchone()
        if row is None:
            return None
        slot = self._slot_row_to_dict(row, now)
        batch_id = slot['batch_id']
        if batch_id:
            detail = 'Slot displaced: ' + reason
            self.db.execute(
                "UPDATE tasks SET status='blocked', detail=? WHERE batch_id=? AND status='awaiting_live'",
                (detail, batch_id),
            )
            states = [r[0] for r in self.db.execute('SELECT status FROM tasks WHERE batch_id=?', (batch_id,))]
            if states and 'blocked' in states:
                self.db.execute('UPDATE batches SET status=?, detail=? WHERE id=?', ('blocked', detail, batch_id))
            lease = self.db.execute('SELECT batch_id FROM install_lease WHERE singleton=1').fetchone()
            if lease and lease['batch_id'] == batch_id and not keep_install_lease:
                self.db.execute('DELETE FROM install_lease')
        self.db.execute('DELETE FROM release_slot')
        self._bump_generation_tx()
        displaced = dict(
            slot_id=slot['slot_id'],
            batch_id=batch_id,
            stage=slot['stage'],
            holder_title=slot['holder_title'],
            reason=reason,
            displaced_by=displaced_by,
            at=now,
        )
        if reserve_next:
            self._reserve_next_tx(now, preferred_entry_id=preferred_entry_id)
        return displaced

    @staticmethod
    def reclaim_reason(slot, now, directives=None, claim_expired=False):
        """Why another chat may take `slot` over ('expired' or 'orphaned'), or None while its holder keeps it."""
        if slot['stage'] == 'building':
            return None
        if slot['stage'] in ('awaiting_restart', 'reserved') and directives and directives.get('_restart_pending'):
            return None
        if slot['expires_at'] is not None and now >= slot['expires_at']:
            return 'expired'
        if not claim_expired or not slot['holder_requester'] or not directives or not directives.get('_observer_active'):
            return None
        busy = directives.get('busyChatRequesters')
        if not isinstance(busy, list):
            return None
        # The app lists one session key per entry; a holder may have recorded several.
        holder = slot['holder_requester'].items()
        if any(holder & (normalize_requester(r) or {}).items() for r in busy):
            return None
        return 'orphaned'

    def _insert_slot_tx(self, requester, title, batch_id, stage, now, displaced=None):
        norm = normalize_requester(requester)
        if norm:
            self.db.execute("DELETE FROM waitlist WHERE kind='live' AND requester_key=?", (canonical(norm),))
        gen = self._bump_generation_tx()
        ttl = STAGE_TTL_SECONDS[stage]
        self.db.execute(
            'INSERT OR REPLACE INTO release_slot VALUES (1,?,?,?,?,?,?,?,?,?,?,?)',
            (str(uuid.uuid4()), gen, canonical(norm) if norm else None, title or 'verification',
             batch_id, None, stage, now, now, (now + ttl) if ttl is not None else None,
             canonical(displaced) if displaced else None),
        )
        return self.release_slot(now)

    def _transfer_slot_tx(self, slot, requester, now):
        """Give a reclaimed slot of the same batch to a new holder; the batch and its stage stay as they are."""
        norm = normalize_requester(requester)
        ttl = STAGE_TTL_SECONDS[slot['stage']]
        self.db.execute(
            'UPDATE release_slot SET holder_requester=?, stage_updated_at=?, expires_at=? WHERE singleton=1',
            (canonical(norm) if norm else None, now, (now + ttl) if ttl is not None else None),
        )
        return self.release_slot(now)

    def _reclaim_slot_for_batch(self, slot_id, batch, requester, now, directives, claim_expired):
        """Bind a reclaimable slot to `batch`; None when its holder keeps it or the batch cannot use it."""
        if batch['status'] not in ('awaiting_live', 'verified', 'published'):
            return None
        with self.transaction():
            slot = self.release_slot(now)
            if slot is None or slot['slot_id'] != slot_id:
                return None
            reason = self.reclaim_reason(slot, now, directives, claim_expired)
            if reason is None:
                return None
            if slot['batch_id'] == batch['id']:
                return self._transfer_slot_tx(slot, requester, now)
            displaced = self._displace_slot_tx(reason, requester_key(requester) or 'manual', now,
                                               reserve_next=False, keep_install_lease=True)
            task = self.status(batch['spec']['task_ids'][0])
            stage = 'awaiting_install' if batch['status'] == 'awaiting_live' else 'publishing'
            return self._insert_slot_tx(requester, task['spec'].get('title', task['id']), batch['id'], stage, now, displaced)

    def _reconcile_directives_tx(self, directives, now):
        """Apply Switchboard App's outbound host-directives.json inside an open transaction."""
        if not directives:
            return
        removed = directives.get('removedWaitlistIds')
        if isinstance(removed, list):
            for entry_id in removed:
                if isinstance(entry_id, str) and entry_id:
                    slot = self.release_slot(now)
                    self.db.execute('DELETE FROM waitlist WHERE id=?', (entry_id,))
                    if slot and slot['stage'] == 'reserved' and slot['reserved_entry_id'] == entry_id:
                        self.db.execute('DELETE FROM release_slot')
                        self._bump_generation_tx()
                        self._reserve_next_tx(now)

        demoted = directives.get('demotedWaitlistIds')
        if isinstance(demoted, list):
            current_gen = self._generation_tx()
            for item in demoted:
                if not isinstance(item, dict):
                    continue
                entry_id = item.get('id')
                gen = item.get('generation')
                if not isinstance(entry_id, str) or not isinstance(gen, int):
                    continue
                row = self.db.execute("SELECT * FROM waitlist WHERE id=? AND status='waiting'", (entry_id,)).fetchone()
                if row is None or gen > current_gen:
                    continue
                attempts = int(row['attempts']) + 1
                if attempts < MAX_WAITLIST_ATTEMPTS:
                    self.db.execute('UPDATE waitlist SET attempts=?, queued_at=? WHERE id=?', (attempts, now, entry_id))
                else:
                    self.db.execute("UPDATE waitlist SET attempts=?, status='missed' WHERE id=?", (attempts, entry_id))
                slot = self.release_slot(now)
                if slot and slot['stage'] == 'reserved' and slot['reserved_entry_id'] == entry_id:
                    self.db.execute('DELETE FROM release_slot')
                    self._bump_generation_tx()
                    self._reserve_next_tx(now)

        preferred = None
        reserved_dir = directives.get('reservedWaitlist')
        if isinstance(reserved_dir, dict) and isinstance(reserved_dir.get('entry_id'), str):
            preferred = reserved_dir['entry_id']

        forced = directives.get('forceReleasedSlots')
        if isinstance(forced, list):
            slot = self.release_slot(now)
            if slot:
                for item in forced:
                    if isinstance(item, dict) and item.get('slot_id') == slot['slot_id']:
                        reason = item.get('reason') if isinstance(item.get('reason'), str) and item.get('reason') else 'host_force_release'
                        self._displace_slot_tx(reason, 'host_directive', now, reserve_next=True, preferred_entry_id=preferred)
                        break

        # The app took these builds back after a failed restart, so nobody can confirm them live. The host repeats an item
        # until it sees the result; without tasks awaiting confirmation there is nothing left to end.
        rolled_back = directives.get('rolledBackBatches')
        for item in rolled_back if isinstance(rolled_back, list) else ():
            batch_id = item.get('batch_id') if isinstance(item, dict) else None
            if not isinstance(batch_id, str) or not batch_id:
                continue
            reason = item.get('reason')
            detail = 'Rolled back: ' + (reason[:200] if isinstance(reason, str) and reason else 'unknown')
            if not self.db.execute("UPDATE tasks SET status='blocked', detail=? WHERE batch_id=? AND status='awaiting_live'",
                                   (detail, batch_id)).rowcount:
                continue
            self.db.execute("UPDATE batches SET status='blocked', detail=? WHERE id=?", (detail, batch_id))
            self.db.execute('DELETE FROM install_lease WHERE batch_id=?', (batch_id,))
            if self.db.execute('DELETE FROM release_slot WHERE batch_id=?', (batch_id,)).rowcount:
                self._bump_generation_tx()
                self._reserve_next_tx(now, preferred_entry_id=preferred)

        # Pause awaiting_restart and reserved TTL while app reports a pending restart.
        slot = self.release_slot(now)
        if slot and slot['stage'] in ('awaiting_restart', 'reserved') and directives.get('_restart_pending'):
            paused_exp = max(slot['expires_at'] or 0.0, now + STAGE_TTL_SECONDS[slot['stage']])
            self.db.execute('UPDATE release_slot SET expires_at=? WHERE singleton=1', (paused_exp,))

        # Extend reserved/preparing/fixing TTL while host reports the holder chat is actively busy (capped).
        busy_list = directives.get('busyChatRequesters')
        if slot and isinstance(busy_list, list) and slot['holder_requester']:
            busy_keys = {requester_key(r) for r in busy_list if normalize_requester(r)}
            holder_key = requester_key(slot['holder_requester'])
            if holder_key in busy_keys:
                if slot['stage'] == 'reserved':
                    new_exp = max(slot['expires_at'] or 0.0, slot['stage_updated_at'] + BUSY_RESERVED_TTL_SECONDS)
                    self.db.execute('UPDATE release_slot SET expires_at=? WHERE singleton=1', (new_exp,))
                elif slot['stage'] in ('preparing', 'fixing'):
                    cap = slot['stage_updated_at'] + BUSY_HARD_CAP_SECONDS
                    target = min(now + STAGE_TTL_SECONDS[slot['stage']], cap)
                    new_exp = max(slot['expires_at'] or 0.0, target)
                    self.db.execute('UPDATE release_slot SET expires_at=? WHERE singleton=1', (new_exp,))

        # Honor host reservation when slot is empty (or expired reserved) and preferred entry is waiting.
        slot = self.release_slot(now)
        if preferred and (slot is None or (slot['stage'] == 'reserved' and slot['reserved_entry_id'] != preferred)):
            row = self.db.execute("SELECT * FROM waitlist WHERE id=? AND kind='live' AND status='waiting'", (preferred,)).fetchone()
            if row is not None:
                if slot is not None:
                    self.db.execute('DELETE FROM release_slot')
                self._reserve_next_tx(now, preferred_entry_id=preferred)

    def reconcile_directives(self, directives, now=None):
        if not directives:
            return
        now = time.time() if now is None else float(now)
        with self.transaction():
            self._reconcile_directives_tx(directives, now)

    def _enqueue_waitlist_tx(self, requester, title, kind, now):
        norm = normalize_requester(requester)
        if not norm:
            raise ValueError('waitlist requires a chat session requester')
        rkey = canonical(norm)
        existing = self.db.execute(
            'SELECT * FROM waitlist WHERE kind=? AND requester_key=?', (kind, rkey)
        ).fetchone()
        if existing:
            if existing['status'] != 'waiting':
                self.db.execute(
                    "UPDATE waitlist SET title=?, status='waiting', attempts=0, queued_at=? WHERE id=?",
                    (title, now, existing['id']),
                )
            else:
                self.db.execute('UPDATE waitlist SET title=? WHERE id=?', (title, existing['id']))
            entry_id = existing['id']
        else:
            entry_id = str(uuid.uuid4())
            self.db.execute(
                "INSERT INTO waitlist VALUES (?,?,?,?,?,?,0,'waiting')",
                (entry_id, kind, canonical(norm), rkey, title, now),
            )
        rows = self.db.execute(
            "SELECT id FROM waitlist WHERE kind=? AND status='waiting' ORDER BY queued_at, id", (kind,)
        ).fetchall()
        position = next((i + 1 for i, r in enumerate(rows) if r['id'] == entry_id), len(rows))
        row = self.db.execute('SELECT * FROM waitlist WHERE id=?', (entry_id,)).fetchone()
        entry = dict(id=row['id'], kind=row['kind'], requester=json.loads(row['requester']),
                     title=row['title'], queued_at=row['queued_at'], attempts=row['attempts'], status=row['status'])
        return entry, position

    def enqueue_waitlist(self, requester, title, kind='live', now=None, directives=None):
        now = time.time() if now is None else float(now)
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            return self._enqueue_waitlist_tx(requester, title, kind, now)

    def dequeue_waitlist(self, entry_id=None, requester=None, now=None, directives=None):
        now = time.time() if now is None else float(now)
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            removed = 0
            if entry_id:
                slot = self.release_slot(now)
                removed = self.db.execute('DELETE FROM waitlist WHERE id=?', (entry_id,)).rowcount
                if slot and slot['stage'] == 'reserved' and slot['reserved_entry_id'] == entry_id:
                    self.db.execute('DELETE FROM release_slot')
                    self._bump_generation_tx()
                    self._reserve_next_tx(now)
            elif requester is not None:
                rkey = requester_key(requester)
                if rkey:
                    rows = self.db.execute('SELECT id FROM waitlist WHERE requester_key=?', (rkey,)).fetchall()
                    ids = [r['id'] for r in rows]
                    removed = self.db.execute('DELETE FROM waitlist WHERE requester_key=?', (rkey,)).rowcount
                    slot = self.release_slot(now)
                    if slot and slot['stage'] == 'reserved' and slot['reserved_entry_id'] in ids:
                        self.db.execute('DELETE FROM release_slot')
                        self._bump_generation_tx()
                        self._reserve_next_tx(now)
            return {'removed': removed, 'waitlist': self.waitlist()}

    def _can_rebind_slot_tx(self, slot, requester, new_batch_id, new_stage, now):
        """Strict 6-condition check inside BEGIN IMMEDIATE before rebinding a slot to a new retry batch."""
        norm = normalize_requester(requester)
        if norm is None or not self._same_owner(slot, norm):
            return False
        if slot['stage'] not in ('preparing', 'building', 'fixing'):
            return False
        if new_stage not in REBIND_TARGET_STAGES:
            return False
        if new_batch_id is not None:
            new_batch = self.batch(new_batch_id)
            if new_batch is None:
                return False
            task_ids = new_batch['spec'].get('task_ids') or []
            if not task_ids:
                return False
            caller_key = canonical(norm)
            if any(requester_key(self.task_requester(tid)) != caller_key for tid in task_ids):
                return False
            if new_batch['status'] not in _REBIND_COMPATIBLE_BATCH_STATUSES.get(new_stage, frozenset()):
                return False
        old_batch_id = slot['batch_id']
        if old_batch_id is not None:
            old_batch = self.batch(old_batch_id)
            if old_batch is not None and old_batch['status'] not in REBINDABLE_TERMINAL:
                return False
            lease = self.install_lease(now)
            if lease is not None and lease['active'] and lease['batch_id'] == old_batch_id:
                return False
        return True

    def _check_running_old_batch_tx(self, slot, requester, new_batch_id, new_stage):
        old_batch_id = slot['batch_id']
        if old_batch_id is None or old_batch_id == new_batch_id or new_stage not in REBIND_TARGET_STAGES:
            return
        norm = normalize_requester(requester)
        if norm is None or not self._same_owner(slot, norm):
            return
        old_batch = self.batch(old_batch_id)
        if old_batch is not None and old_batch['status'] == 'running':
            raise SlotDisplaced({
                'state': 'displaced',
                'batch_id': new_batch_id,
                'reason': f"previous batch {old_batch_id} is still running; if its process died, run verify-project.py recover first",
                'current_slot': slot,
            })

    def acquire_slot(self, requester, title, now=None, directives=None, allow_enqueue=True, stage='preparing', batch_id=None,
                     claim_expired=False):
        now = time.time() if now is None else float(now)
        norm = normalize_requester(requester)
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            slot = self.release_slot(now)
            displaced = None
            if slot is not None:
                if self._same_owner(slot, norm):
                    target_stage = stage if slot['stage'] == 'reserved' else (stage if stage == 'building' else slot['stage'])
                    ttl = STAGE_TTL_SECONDS[target_stage]
                    new_exp = (now + ttl) if ttl is not None else None
                    if slot['batch_id'] is not None and slot['batch_id'] != batch_id:
                        self._check_running_old_batch_tx(slot, norm, batch_id, target_stage)
                        if self._can_rebind_slot_tx(slot, norm, batch_id, target_stage, now):
                            new_batch = batch_id
                        else:
                            new_batch = slot['batch_id']
                    else:
                        new_batch = batch_id if batch_id is not None else slot['batch_id']
                    if slot['reserved_entry_id']:
                        self.db.execute('DELETE FROM waitlist WHERE id=?', (slot['reserved_entry_id'],))
                    if norm:
                        self.db.execute("DELETE FROM waitlist WHERE kind='live' AND requester_key=?", (canonical(norm),))
                    self.db.execute(
                        'UPDATE release_slot SET stage=?, batch_id=?, reserved_entry_id=NULL, holder_title=?, stage_updated_at=?, expires_at=? WHERE singleton=1',
                        (target_stage, new_batch, title or slot['holder_title'], now, new_exp),
                    )
                    return {'state': 'acquired', 'slot': self.release_slot(now), 'displaced': None}
                reclaim = self.reclaim_reason(slot, now, directives, claim_expired)
                if reclaim and batch_id is not None and slot['batch_id'] == batch_id:
                    return {'state': 'acquired', 'slot': self._transfer_slot_tx(slot, norm, now), 'displaced': None}
                if reclaim:
                    displaced = self._displace_slot_tx(reclaim, requester_key(norm) or 'manual', now, reserve_next=False,
                                                       keep_install_lease=claim_expired)
                    slot = None
                else:
                    if allow_enqueue and norm:
                        entry, pos = self._enqueue_waitlist_tx(norm, title, 'live', now)
                        return {'state': 'queued', 'position': pos, 'entry': entry, 'holder': slot}
                    return {'state': 'busy', 'holder': slot}
            # Slot is free: respect any existing live waiter ahead of us!
            head = self.db.execute(
                "SELECT * FROM waitlist WHERE kind='live' AND status='waiting' ORDER BY queued_at, id LIMIT 1"
            ).fetchone()
            if head is not None and (norm is None or head['requester_key'] != canonical(norm)):
                reserved = self._reserve_next_tx(now, preferred_entry_id=head['id'])
                if allow_enqueue and norm:
                    entry, pos = self._enqueue_waitlist_tx(norm, title, 'live', now)
                    return {'state': 'queued', 'position': pos, 'entry': entry, 'holder': reserved}
                return {'state': 'busy', 'holder': reserved}
            return {'state': 'acquired', 'slot': self._insert_slot_tx(norm, title, batch_id, stage, now, displaced),
                    'displaced': displaced}

    def check_slot_ownership(self, batch_id, requester=None, now=None, directives=None, require_slot_for_live=True,
                             claim_expired=False):
        """CAS check before install/confirm-live/publish/fail-live/reconcile. Raises SlotDisplaced on mismatch, unless
        the other holder's slot is reclaimable (`reclaim_reason`); then `batch_id` takes the slot."""
        now = time.time() if now is None else float(now)
        if directives:
            self.reconcile_directives(directives, now)
        batch = self.batch(batch_id) if batch_id else None
        if batch and batch['status'] == 'blocked' and (batch.get('detail') or '').startswith('Slot displaced:'):
            raise SlotDisplaced({'state': 'displaced', 'batch_id': batch_id, 'reason': batch['detail']})
        slot = self.release_slot(now)
        is_live = bool(batch and batch['spec'].get('needs_live'))
        if slot is None:
            if is_live and require_slot_for_live:
                # Allow legacy tests where no release_slot was ever created for this batch only if generation == 1
                # and no displacement occurred; once slot is active/displaced, missing slot means displaced.
                if self._generation_tx() > 1:
                    raise SlotDisplaced({'state': 'displaced', 'batch_id': batch_id, 'reason': 'release slot was released or displaced'})
            return None
        if not is_live:
            return slot
        if slot['batch_id'] is not None and slot['batch_id'] != batch_id:
            reason = f"release slot now belongs to batch {slot['batch_id']} ({slot['holder_title']})"
        elif requester is not None and slot['holder_requester'] is not None and not self._same_owner(slot, requester):
            reason = f"release slot belongs to another chat ({slot['holder_title']})"
        else:
            return slot
        reclaimed = self._reclaim_slot_for_batch(slot['slot_id'], batch, requester, now, directives, claim_expired)
        if reclaimed is None:
            raise SlotDisplaced({'state': 'displaced', 'batch_id': batch_id, 'reason': reason, 'current_slot': slot})
        return reclaimed

    def advance_slot_stage(self, batch_id, new_stage, now=None, requester=None, directives=None):
        """Move the active slot to a new stage if it belongs to batch_id or passes strict rebind checks."""
        now = time.time() if now is None else float(now)
        if new_stage not in SLOT_STAGES:
            raise ValueError('Invalid slot stage: ' + str(new_stage))
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            slot = self.release_slot(now)
            if slot is None:
                return None
            if slot['batch_id'] not in (None, batch_id):
                self._check_running_old_batch_tx(slot, requester, batch_id, new_stage)
                if not self._can_rebind_slot_tx(slot, requester, batch_id, new_stage, now):
                    return slot
            ttl = STAGE_TTL_SECONDS[new_stage]
            self.db.execute(
                'UPDATE release_slot SET stage=?, batch_id=?, stage_updated_at=?, expires_at=? WHERE singleton=1',
                (new_stage, batch_id, now, (now + ttl) if ttl is not None else None),
            )
            return self.release_slot(now)

    def complete_slot_for_batch(self, batch_id, now=None, directives=None):
        """Release the slot normally when batch_id finishes (publish/fail-live/cancel/allow_publish=false)."""
        now = time.time() if now is None else float(now)
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            slot = self.release_slot(now)
            if slot is None or (slot['batch_id'] is not None and slot['batch_id'] != batch_id):
                return None
            self.db.execute('DELETE FROM release_slot')
            self._bump_generation_tx()
            return self._reserve_next_tx(now)

    def release_slot_cmd(self, requester=None, force=False, reason='Released by owner', now=None, directives=None,
                         claim_expired=False):
        now = time.time() if now is None else float(now)
        with self.executor():
            with self.transaction():
                self._reconcile_directives_tx(directives, now)
                slot = self.release_slot(now)
                if slot is None:
                    return {'state': 'already_free', 'slot_generation': self._generation_tx(), 'next_slot': None}
                if force:
                    displaced = self._displace_slot_tx(reason, 'cli_force', now, reserve_next=True)
                    return {'state': 'force_released', 'displaced': displaced, 'next_slot': self.release_slot(now)}
                if not self._same_owner(slot, requester):
                    reclaim = self.reclaim_reason(slot, now, directives, claim_expired)
                    if reclaim:
                        displaced = self._displace_slot_tx(reclaim, requester_key(requester) or 'manual', now,
                                                           keep_install_lease=True)
                        return {'state': 'reclaimed', 'displaced': displaced, 'next_slot': self.release_slot(now)}
                    raise SlotDisplaced({
                        'state': 'refused',
                        'reason': f"release slot belongs to {slot['holder_title']}; use --force to release another holder",
                        'current_slot': slot,
                    })
                self.db.execute('DELETE FROM release_slot')
                self._bump_generation_tx()
                next_slot = self._reserve_next_tx(now)
                return {'state': 'released', 'next_slot': next_slot}

    def release_slot_for_batch(self, batch_id, requester=None, reason='Released by owner', now=None, directives=None):
        """Release the slot only while `batch_id` holds it. The batch keeps its state, so it can claim the slot again."""
        now = time.time() if now is None else float(now)
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            slot = self.release_slot(now)
            if slot is None or slot['batch_id'] != batch_id:
                return {'state': 'not_held', 'batch_id': batch_id, 'current_slot': slot}
            if slot['stage'] == 'building' or not self._same_owner(slot, requester):
                raise SlotDisplaced({'state': 'refused', 'batch_id': batch_id, 'current_slot': slot,
                                     'reason': f"release slot of batch {batch_id} is building or belongs to another chat ({slot['holder_title']})"})
            self.db.execute('DELETE FROM release_slot')
            self._bump_generation_tx()
            return {'state': 'released', 'batch_id': batch_id, 'reason': reason, 'next_slot': self._reserve_next_tx(now)}

    def claim_autonomous_restart(self, batch_id, ttl=INSTALL_LEASE_LIMIT_SECONDS, requester=None, now=None, directives=None):
        """Take the slot in stage `awaiting_restart` for a build that the app installs or publishes by itself.

        A batch that lost the slot to another chat was only blocked by that, so it becomes usable again; the app proves
        separately that the installed build is still this batch."""
        now = time.time() if now is None else float(now)
        if requester is not None:
            raise ValueError('claim-autonomous-restart is only for the Switchboard app, not for a chat')
        if ttl <= 0:
            raise ValueError('ttl must be positive')
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            batch = self.batch(batch_id)
            if batch is None:
                raise KeyError(batch_id)
            was_displaced = batch['status'] == 'blocked' and (batch['detail'] or '').startswith('Slot displaced:')
            if batch['status'] not in ('awaiting_live', 'verified') and not was_displaced:
                raise SlotDisplaced({'state': 'unusable', 'batch_id': batch_id, 'reason': f"batch {batch_id} is {batch['status']}"})
            lease = self.install_lease(now)
            if lease and lease['active'] and lease['batch_id'] != batch_id and lease['age_seconds'] < INSTALL_LEASE_LIMIT_SECONDS:
                raise SlotDisplaced({'state': 'busy', 'batch_id': batch_id, 'install_lease': lease,
                                     'reason': f"installed batch {lease['batch_id']} still waits for its live confirmation"})
            slot, displaced = self.release_slot(now), None
            if slot is not None and slot['batch_id'] != batch_id:
                reclaim = self.reclaim_reason(slot, now, directives)
                if reclaim is None:
                    raise SlotDisplaced({'state': 'busy', 'batch_id': batch_id, 'current_slot': slot,
                                         'reason': f"release slot belongs to {slot['holder_title']}"})
                displaced = self._displace_slot_tx(reclaim, 'autonomous', now, reserve_next=False)
            if was_displaced:
                self.db.execute("UPDATE tasks SET status='awaiting_live',detail=NULL WHERE batch_id=? AND status='blocked' AND detail=?",
                                (batch_id, batch['detail']))
                self.db.execute("UPDATE batches SET status='awaiting_live',detail=NULL WHERE id=?", (batch_id,))
            task = self.status(batch['spec']['task_ids'][0])
            self._insert_slot_tx(None, task['spec'].get('title', task['id']), batch_id, 'awaiting_restart', now, displaced)
            self.db.execute('UPDATE release_slot SET expires_at=? WHERE singleton=1', (now + ttl,))
            return {'state': 'claimed', 'slot': self.release_slot(now), 'displaced': displaced}

    def renew_slot(self, batch_id, ttl=INSTALL_LEASE_LIMIT_SECONDS, requester=None, now=None, directives=None):
        """Extend the slot that `batch_id` still holds, also after its time ran out while the Mac slept."""
        now = time.time() if now is None else float(now)
        if ttl <= 0:
            raise ValueError('ttl must be positive')
        with self.transaction():
            self._reconcile_directives_tx(directives, now)
            slot = self.release_slot(now)
            if slot is None or slot['batch_id'] != batch_id or not self._same_owner(slot, requester):
                raise SlotDisplaced({'state': 'free' if slot is None else 'displaced', 'batch_id': batch_id, 'current_slot': slot,
                                     'reason': f'batch {batch_id} does not hold the release slot'})
            if slot['expires_at'] is not None:
                self.db.execute('UPDATE release_slot SET expires_at=? WHERE singleton=1', (max(slot['expires_at'], now + ttl),))
            return {'state': 'renewed', 'slot': self.release_slot(now)}

    def install_lease(self, now):
        """The batch whose bundle `install` last placed in build/, and whether it still holds it.

        A holder keeps the lease only while a task awaits live confirmation. Successful or failed
        live verification ends the hold; publication uses the archived snapshot and saved evidence,
        not the installed bundle. Restart and chat completion alone do not change task state.
        Expiry is the caller's policy."""
        row = self.db.execute('SELECT * FROM install_lease WHERE singleton=1').fetchone()
        if row is None:
            return None
        batch = self.batch(row['batch_id'])
        tasks = [self.status(task_id) for task_id in (batch['spec']['task_ids'] if batch else [])]
        pending = [t for t in tasks if t and t['status'] == 'awaiting_live']
        waiting_for = 'live confirmation' if pending else None
        return dict(batch_id=row['batch_id'], installed_at=row['installed_at'],
                    age_seconds=max(0.0, now - row['installed_at']), active=bool(pending), waiting_for=waiting_for,
                    tasks=[dict(id=t['id'], title=t['spec'].get('title', t['id']), status=t['status']) for t in tasks if t],
                    displaced=json.loads(row['displaced']) if row['displaced'] else None)

    def record_install_lease(self, batch_id, installed_at, displaced=None):
        """Record durable intent before the bundle is replaced; returns the previous row for an exact rollback."""
        with self.transaction():
            previous = self.db.execute('SELECT * FROM install_lease WHERE singleton=1').fetchone()
            self.db.execute('INSERT OR REPLACE INTO install_lease VALUES (1,?,?,?)',
                            (batch_id, installed_at, canonical(displaced) if displaced else None))
        return dict(previous) if previous else None

    def restore_install_lease(self, previous):
        with self.transaction():
            self.db.execute('DELETE FROM install_lease')
            if previous:
                self.db.execute('INSERT INTO install_lease VALUES (?,?,?,?)', (previous['singleton'], previous['batch_id'],
                                previous['installed_at'], previous['displaced']))

    def projection(self, now=None):
        now = time.time() if now is None else float(now)
        tasks = []
        # The app reads these two to find the chat behind a commit on main (RunningBuild.swift).
        requesters = {r['task_id']: json.loads(r['requester']) for r in self.db.execute('SELECT * FROM task_requesters') if r['requester']}
        commits = {r['task_id']: r['commit_id'] for r in self.db.execute('SELECT * FROM publications')}
        for row in self.status():
            times = self.db.execute('SELECT * FROM state_times WHERE entity=?', ('task:' + row['id'],)).fetchone()
            display_status = row['status']
            if display_status == 'queued' and any(
                self.status(dependency)['status'] not in ('verified', 'published')
                for dependency in row['spec']['dependencies']
            ):
                display_status = 'waiting_dependencies'
            tasks.append(dict(id=row['id'], title=row['spec'].get('title', row['id']),
                status=display_status, blocker=row['detail'], batch_id=row['batch_id'],
                created_at=row['created'], updated_at=times['updated'] if times else row['created'],
                **({'requester': requesters[row['id']]} if row['id'] in requesters else {}),
                **({'commit': commits[row['id']]} if row['id'] in commits else {})))
        batches = []
        for row in self.db.execute('SELECT * FROM batches ORDER BY created,id'):
            item = self._record(row)
            times = self.db.execute('SELECT * FROM state_times WHERE entity=?', ('batch:' + item['id'],)).fetchone()
            batches.append(dict(id=item['id'], status=item['status'], created_at=item['created'],
                started_at=times['started'] if times else None, finished_at=times['finished'] if times else None,
                checks=item['spec']['checks'], log=str(self.root / 'logs'), blocker=item['detail']))
        return dict(
            schemaVersion=1,
            tasks=tasks,
            batches=batches,
            slot_generation=self._generation_tx(),
            release_slot=self.release_slot(now),
            waitlist=self.waitlist(),
        )

    def project_status(self):
        with open(self.root / 'projection.lock', 'a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            temporary = self.root / ('status-' + uuid.uuid4().hex + '.tmp')
            temporary.write_text(canonical(self.projection()) + '\n')
            os.replace(temporary, self.root / 'status.json')

    def result_key(self, snapshot_identity, checks, toolchain, restrictions):
        """Identity must include the resolved combined tree and pinned tool inputs."""
        if not snapshot_identity:
            raise ValueError('Resolved snapshot identity is required')
        return hashlib.sha256(canonical(dict(snapshot=snapshot_identity,
            checks=normalize_checks(checks), toolchain=toolchain, restrictions=restrictions)).encode()).hexdigest()

    def cached_result(self, snapshot_identity, checks, toolchain, restrictions):
        key = self.result_key(snapshot_identity, checks, toolchain, restrictions)
        row = self.db.execute('SELECT batch_id FROM results WHERE identity=?', (key,)).fetchone()
        return self.batch(row['batch_id']) if row else None

    def record_result(self, batch_id, snapshot_identity):
        with self.transaction():
            batch = self.batch(batch_id)
            if not batch or batch['status'] not in ('verified', 'awaiting_live', 'published'):
                raise ValueError('Only completed machine checks can be cached')
            spec = batch['spec']
            key = self.result_key(snapshot_identity, spec['checks'], spec['toolchain'], spec['restrictions'])
            self.db.execute('INSERT OR IGNORE INTO results VALUES (?,?)', (key, batch_id))

    def transition(self, task_id, status, detail=None, commit=None):
        """Explicit live-verification/publication gates, never automatic publication. `commit` is the published commit."""
        allowed = {'awaiting_live': {'verified', 'blocked'}, 'verified': {'published'}}
        with self.transaction():
            task = self.status(task_id)
            if task is None or status not in allowed.get(task['status'], set()):
                raise ValueError('Invalid task state transition')
            self.db.execute('UPDATE tasks SET status=?,detail=? WHERE id=?', (status, detail, task_id))
            if commit:
                self.db.execute('INSERT OR REPLACE INTO publications VALUES (?,?)', (task_id, commit))
            if task['batch_id']:
                states = [row[0] for row in self.db.execute('SELECT status FROM tasks WHERE batch_id=?', (task['batch_id'],))]
                aggregate = 'published' if all(s == 'published' for s in states) else ('verified' if all(s in ('verified', 'published') for s in states) else ('blocked' if 'blocked' in states else None))
                if aggregate:
                    self.db.execute('UPDATE batches SET status=?,detail=? WHERE id=?', (aggregate, detail, task['batch_id']))
        return self.status(task_id)

    def close(self):
        self.db.close()

    @contextlib.contextmanager
    def transaction(self):
        self.db.execute('BEGIN IMMEDIATE')
        try:
            yield
            self.db.execute('COMMIT')
            self.project_status()
        except BaseException:
            if self.db.in_transaction:
                self.db.execute('ROLLBACK')
            raise

    def _record(self, row):
        if row is None:
            return None
        result = dict(row)
        result['spec'] = json.loads(result['spec'])
        return result

    def status(self, task_id=None):
        if task_id is not None:
            return self._record(self.db.execute('SELECT * FROM tasks WHERE id=?', (task_id,)).fetchone())
        return [self._record(r) for r in self.db.execute('SELECT * FROM tasks ORDER BY created,id')]

    def batch(self, batch_id):
        return self._record(self.db.execute('SELECT * FROM batches WHERE id=?', (batch_id,)).fetchone())

    def consecutive_failures(self, requester, base):
        """Failed batches in a row for this requester on this base commit."""
        row = self.db.execute('SELECT consecutive_failures FROM failure_streaks WHERE requester_key=? AND base=?',
                              (streak_key(requester), base)).fetchone()
        return int(row['consecutive_failures']) if row else 0

    def check_failure_cap(self, requester, base, override=False, scope_reason=None):
        failures = self.consecutive_failures(requester, base)
        if failures < MAX_CONSECUTIVE_FAILURES:
            return
        if override and isinstance(scope_reason, str) and scope_reason.strip():
            return
        raise ValueError(f'{failures} consecutive verification batches failed on base {base[:12]}; stop and find the cause '
                         'with targeted local checks. To submit again on this base, pass --override-failure-cap '
                         '--scope-reason "what changed since the last failure"')

    def submit(self, task, requester=None):
        spec = dict(task)
        if set(spec) - {'id', 'base', 'snapshot_id', 'checks', 'restrictions', 'needs_live', 'dependencies', 'patch', 'patch_digest', 'title', 'toolchain', 'scope_reason',
                      'allow_full_native_tests', 'override_failure_cap', 'web_source_root'}:
            raise ValueError('Unknown task fields')
        for key in ('id', 'base', 'snapshot_id'):
            if not isinstance(spec.get(key), str) or not spec[key]:
                raise ValueError('Required nonempty field: ' + key)
        if 'scope_reason' in spec and (not isinstance(spec['scope_reason'], str) or not spec['scope_reason'].strip()):
            raise ValueError('scope_reason must be a nonblank string')
        for key in ('allow_full_native_tests', 'override_failure_cap'):
            if type(spec.get(key, False)) is not bool:
                raise ValueError(key + ' must be a boolean')
        if 'web_source_root' in spec and (not isinstance(spec['web_source_root'], str) or not os.path.isabs(spec['web_source_root'])):
            raise ValueError('web_source_root must be an absolute path')
        spec['checks'] = normalize_checks(spec.get('checks', []))
        spec.setdefault('restrictions', {})
        spec.setdefault('toolchain', {})
        spec.setdefault('needs_live', False)
        spec['dependencies'] = sorted(set(spec.get('dependencies', [])))
        if not isinstance(spec['restrictions'], dict) or type(spec['needs_live']) is not bool:
            raise ValueError('Invalid restrictions or needs_live')
        if any(not isinstance(d, str) for d in spec['dependencies']) or spec['id'] in spec['dependencies']:
            raise ValueError('Invalid dependencies')
        identity = {k: v for k, v in spec.items() if k != 'id'}
        fingerprint = hashlib.sha256(canonical(identity).encode()).hexdigest()
        norm_req = normalize_requester(requester)
        now = time.time()
        with self.transaction():
            old = self.status(spec['id'])
            if old:
                if old['fingerprint'] != fingerprint:
                    raise ValueError('Task ID already has different immutable input')
                return old
            self.check_failure_cap(norm_req, spec['base'], spec.get('override_failure_cap', False), spec.get('scope_reason'))
            for dependency in spec['dependencies']:
                if self.status(dependency) is None:
                    raise ValueError('Unknown dependency: ' + dependency)
            reused = None
            self.db.execute('INSERT INTO tasks VALUES (?,?,?,?,?,?,?)',
                (spec['id'], fingerprint, canonical(spec), 'verified' if reused else 'queued', reused['batch_id'] if reused else None, now, 'Exact input result reused' if reused else None))
            if norm_req is not None:
                self.db.execute('INSERT OR REPLACE INTO task_requesters VALUES (?,?)', (spec['id'], canonical(norm_req)))
            # Refresh preparing/fixing TTL when the slot owner submits a new/fixed task.
            slot = self.release_slot(now)
            if slot and slot['stage'] in ('preparing', 'fixing') and self._same_owner(slot, norm_req):
                ttl = STAGE_TTL_SECONDS[slot['stage']]
                self.db.execute('UPDATE release_slot SET stage_updated_at=?, expires_at=? WHERE singleton=1', (now, now + ttl))
        return self.status(spec['id'])

    def cancel(self, task_id, reason=None):
        with self.transaction():
            row = self.status(task_id)
            if row is None:
                raise KeyError(task_id)
            if row['status'] in ('queued', 'planned'):
                detail = 'Cancelled before execution' + (f': {reason}' if reason else '')
                self.db.execute("UPDATE tasks SET status='cancelled',detail=? WHERE id=?", (detail, task_id))
                if row['batch_id']:
                    self.db.execute("UPDATE batches SET status='cancelled',detail='Batch invalidated by task cancellation' WHERE id=? AND status='planned'", (row['batch_id'],))
                    self.db.execute("UPDATE tasks SET status='queued',batch_id=NULL WHERE batch_id=? AND status='planned'", (row['batch_id'],))
            elif row['status'] == 'running':
                raise ValueError('Running verification cannot be safely cancelled; stop runner explicitly')
        return self.status(task_id)

    def cancel_batch(self, batch_id, reason=None, now=None):
        now = time.time() if now is None else float(now)
        with self.transaction():
            batch = self.batch(batch_id)
            if batch is None:
                raise KeyError(batch_id)
            tasks = self.db.execute('SELECT id, status FROM tasks WHERE batch_id=?', (batch_id,)).fetchall()
            for state in ('running', 'published'):
                blocking = [t['id'] for t in tasks if t['status'] == state]
                if blocking or batch['status'] == state:
                    raise CancelRefused({'state': 'refused', 'kind': 'batch', 'batch_id': batch_id, 'tasks': blocking,
                                         'reason': f'batch {batch_id} is {state} and cannot be cancelled'})
            detail = 'Batch cancelled' + (f': {reason}' if reason else '')
            self.db.execute("UPDATE tasks SET status='cancelled',detail=? WHERE batch_id=? AND status IN ('queued','planned','awaiting_live')",
                            (detail, batch_id))
            self.db.execute("UPDATE batches SET status='cancelled',detail=? WHERE id=?", (detail, batch_id))
            self.db.execute('DELETE FROM install_lease WHERE batch_id=?', (batch_id,))
        # complete_slot_for_batch also frees a slot without a batch, which here may belong to another chat.
        slot = self.release_slot(now)
        if slot and slot['batch_id'] == batch_id:
            self.complete_slot_for_batch(batch_id, now=now)
        return {'state': 'cancelled', 'kind': 'batch', 'batch_id': batch_id,
                'tasks': [{'id': t['id'], 'status': self.status(t['id'])['status']} for t in tasks]}

    def _plan(self, caller_requester=None, allow_live=True):
        ready = []
        keys = ('base', 'restrictions', 'needs_live', 'toolchain')
        all_tasks = self.status()
        by_id = {task['id']: task for task in all_tasks}
        blocked_states = TERMINAL - {'verified', 'published'}
        caller_key = requester_key(caller_requester)
        slot = self.release_slot()
        slot_key = requester_key(slot['holder_requester']) if slot else None
        for task in all_tasks:
            if task['status'] != 'queued':
                continue
            dependencies = [by_id[d] for d in task['spec']['dependencies']]
            if any(d['status'] in blocked_states for d in dependencies):
                self.db.execute("UPDATE tasks SET status='blocked',detail='Dependency did not pass' WHERE id=?", (task['id'],))
                task['status'] = 'blocked'
                continue
            is_live = bool(task['spec'].get('needs_live'))
            if is_live and not allow_live:
                continue
            t_key = requester_key(self.task_requester(task['id']))
            if is_live and (caller_key is not None or slot_key is not None):
                expected_key = caller_key if caller_key is not None else slot_key
                if t_key is not None and t_key != expected_key:
                    continue
            if not is_live and caller_key is not None and t_key is not None and t_key != caller_key:
                continue
            if not ready:
                if any(d['status'] not in ('verified', 'published') for d in dependencies):
                    continue
                ready.append(task)
            elif all(task['spec'][k] == ready[0]['spec'][k] for k in keys):
                if all(d['status'] in ('verified', 'published') or d['id'] in {r['id'] for r in ready} for d in dependencies):
                    ready.append(task)
        if not ready:
            return None
        first = ready[0]['spec']
        compatible = ready
        # Include previously verified dependency patches in the isolated input;
        # their status is not changed by this batch.
        snapshot_tasks = {}
        def include(task):
            for dep in task['spec']['dependencies']:
                include(by_id[dep])
            snapshot_tasks[task['id']] = task['spec']
        for task in compatible:
            include(task)
        batch_id = uuid.uuid4().hex
        spec = {k: first[k] for k in keys}
        spec['tasks'], spec['aliases'] = canonical_snapshot_tasks(list(snapshot_tasks.values()))
        spec.update(id=batch_id, task_ids=[t['id'] for t in compatible], checks=normalize_checks([c for t in compatible for c in t['spec']['checks']]))
        # Taken from every task in the batch: `tasks` omits exact patch aliases, whose own metadata may differ.
        reasons = dict.fromkeys(t['spec']['scope_reason'] for t in compatible if t['spec'].get('scope_reason'))
        if reasons:
            spec['scope_reason'] = '; '.join(reasons)
        if any(t['spec'].get('allow_full_native_tests') for t in compatible):
            spec['allow_full_native_tests'] = True
        web_roots = list(dict.fromkeys(t['spec']['web_source_root'] for t in compatible if t['spec'].get('web_source_root')))
        if web_roots:
            spec['web_source_roots'] = web_roots
        self.db.execute('INSERT INTO batches VALUES (?,?,?,?,?)', (batch_id, canonical(spec), 'planned', time.time(), None))
        self.db.executemany("UPDATE tasks SET status='planned',batch_id=? WHERE id=?", [(batch_id, t['id']) for t in compatible])
        return self.batch(batch_id)

    def plan_batch(self, caller_requester=None, allow_live=True):
        with self.transaction():
            return self._plan(caller_requester=caller_requester, allow_live=allow_live)

    @staticmethod
    def _try_executor_lock(lock):
        # Brief 50 ms retry avoids microsecond collisions with the host observer's non-blocking LOCK_SH probe.
        for attempt in range(5):
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except BlockingIOError:
                if attempt < 4:
                    time.sleep(0.01)
        return False

    @contextlib.contextmanager
    def executor(self):
        # flock survives lease timestamp staleness: a slow live runner is never stolen.
        with open(self.root / 'executor.lock', 'a') as lock:
            if not self._try_executor_lock(lock):
                raise RuntimeError('Verification executor is already active')
            try:
                with self.transaction():
                    self.db.execute("UPDATE tasks SET status='interrupted',detail='Executor ended without a result; explicit resubmission required' WHERE status='running'")
                    self.db.execute("UPDATE batches SET status='interrupted',detail='Executor ended without a result' WHERE status='running'")
                    self.db.execute('INSERT OR REPLACE INTO lease VALUES (1,?,?,?)', (uuid.uuid4().hex, os.getpid(), time.time()))
                yield lock.fileno()
            finally:
                self.db.execute('DELETE FROM lease')

    def recover(self):
        with self.executor():
            pass

    def execute_next(self, runner, resolve_identity=None, caller_requester=None, allow_live=True):
        with self.executor() as lease_fd:
            with self.transaction():
                row = self.db.execute("SELECT * FROM batches WHERE status='planned' ORDER BY created,id LIMIT 1").fetchone()
                batch = self._record(row) if row else None
                if batch and batch['spec'].get('needs_live') and not allow_live:
                    batch = None
                if batch is None:
                    batch = self._plan(caller_requester=caller_requester, allow_live=allow_live)
                if not batch:
                    return None
                batch_id = batch['id']
                active = self.db.execute("SELECT id FROM tasks WHERE batch_id=? AND status='planned'", (batch_id,)).fetchall()
                if not active:
                    self.db.execute("UPDATE batches SET status='cancelled' WHERE id=?", (batch_id,))
                    return self.batch(batch_id)
                admit = getattr(runner, 'admit', None)
                if admit:
                    try:
                        admit(batch['spec'])
                    except VerificationDeferred as error:
                        self.db.execute('UPDATE batches SET detail=? WHERE id=?', (str(error), batch_id))
                        self.db.execute("UPDATE tasks SET detail=? WHERE batch_id=? AND status='planned'", (str(error), batch_id))
                        return self.batch(batch_id)
                self.db.execute("UPDATE batches SET status='running' WHERE id=?", (batch_id,))
                self.db.execute("UPDATE tasks SET status='running' WHERE batch_id=? AND status='planned'", (batch_id,))
            batch['spec']['lease_fd'] = lease_fd
            outcome, detail = ('awaiting_live' if batch['spec']['needs_live'] else 'verified'), None
            completed_checks = 0
            reserved_log = None
            try:
                resolved_identity = resolve_identity(batch['spec']) if resolve_identity else None
                cached = self.cached_result(resolved_identity, batch['spec']['checks'], batch['spec']['toolchain'], batch['spec']['restrictions']) if resolved_identity else None
                if cached:
                    with self.transaction():
                        self._finish(batch_id, outcome, 'Exact machine-check input reused from ' + cached['id'])
                    return self.batch(batch_id)
                for index, check in enumerate(batch['spec']['checks']):
                    log_path = self.root / 'logs' / f'{batch_id}-{index:03d}-{check["kind"]}.log'
                    # Reserve the path exclusively, even when a runner writes nothing.
                    log_path.touch(exist_ok=False)
                    reserved_log = log_path
                    code = runner(batch['spec'], check, log_path)
                    completed_checks += 1
                    reserved_log = None
                    if type(code) is not int or code != 0:
                        outcome, detail = 'failed', f'{check["kind"]} returned {code!r}'
                        break
            except VerificationDeferred as error:
                if reserved_log and reserved_log.exists() and reserved_log.stat().st_size == 0:
                    reserved_log.unlink()
                outcome = 'planned' if completed_checks == 0 else 'blocked'
                detail = str(error) if completed_checks == 0 else 'Capacity unavailable after completed checks; explicit new task required: ' + str(error)
                with self.transaction():
                    self._finish(batch_id, outcome, detail)
                    if completed_checks == 0:
                        self.db.execute("UPDATE state_times SET started=NULL,finished=NULL WHERE entity=?", ('batch:' + batch_id,))
                return self.batch(batch_id)
            except BaseException as error:
                outcome, detail = ('conflict' if isinstance(error, VerificationConflict) else 'interrupted'), f'{type(error).__name__}: {error}'
                with self.transaction():
                    self._finish(batch_id, outcome, detail)
                raise
            with self.transaction():
                self._finish(batch_id, outcome, detail)
            if resolved_identity and outcome in ('verified', 'awaiting_live'):
                self.record_result(batch_id, resolved_identity)
            return self.batch(batch_id)

    def _finish(self, batch_id, outcome, detail):
        self.db.execute('UPDATE batches SET status=?,detail=? WHERE id=?', (outcome, detail, batch_id))
        self.db.execute("UPDATE tasks SET status=?,detail=? WHERE batch_id=? AND status='running'", (outcome, detail, batch_id))
        if outcome in ('failed', 'verified', 'awaiting_live'):
            self._record_streak_tx(batch_id, failed=outcome == 'failed')

    def _record_streak_tx(self, batch_id, failed):
        """Count one failed batch once per requester in it, or end their streaks after a pass."""
        spec = self.batch(batch_id)['spec']
        now = time.time()
        for key in {streak_key(self.task_requester(task_id)) for task_id in spec['task_ids']}:
            self.db.execute(
                '''INSERT INTO failure_streaks VALUES (?,?,?,?,?)
                   ON CONFLICT(requester_key, base) DO UPDATE SET
                     consecutive_failures=CASE WHEN excluded.consecutive_failures=0 THEN 0 ELSE consecutive_failures+1 END,
                     last_batch_id=excluded.last_batch_id, updated_at=excluded.updated_at''',
                (key, spec['base'], int(failed), batch_id, now))

    def prune_batches(self, keep_recent=DEFAULT_PRUNE_KEEP_RECENT, max_age_days=DEFAULT_PRUNE_MAX_AGE_DAYS,
                      now=None, dry_run=False):
        """Prune old terminal batch directories, their logs, and stale result cache rows.

        Protects active (non-terminal) batches, install_lease/release_slot holders, batches with
        non-terminal tasks, recent un-published verified batches, and for 15 minutes the latest published batch.
        Never touches worktree or DB history. Skips the whole run while a check, install or publication holds the
        executor lock, and holds that lock itself, so no archive disappears while another command reads it.
        """
        with open(self.root / 'executor.lock', 'a') as lock:
            if not self._try_executor_lock(lock):
                return {'pruned_batches': [], 'pruned_orphans': [], 'removed_logs': 0, 'kept_batches': 0,
                        'dry_run': bool(dry_run), 'skipped': 'executor_busy'}
            return self._prune_batches_locked(keep_recent, max_age_days, now, dry_run)

    def _prune_batches_locked(self, keep_recent, max_age_days, now, dry_run):
        now = time.time() if now is None else float(now)
        keep_recent = max(0, int(keep_recent))
        max_age_seconds = max(0.0, float(max_age_days) * 86400.0)
        batches_dir = self.root / 'batches'
        logs_dir = self.root / 'logs'

        protected = set()
        install_row = self.db.execute('SELECT batch_id FROM install_lease WHERE singleton=1').fetchone()
        if install_row and install_row['batch_id']:
            protected.add(install_row['batch_id'])
        slot_row = self.db.execute('SELECT batch_id FROM release_slot WHERE singleton=1').fetchone()
        if slot_row and slot_row['batch_id']:
            protected.add(slot_row['batch_id'])
        for row in self.db.execute('SELECT DISTINCT batch_id FROM tasks WHERE batch_id IS NOT NULL AND status NOT IN ({})'.format(
                ','.join('?' for _ in TERMINAL)), tuple(TERMINAL)):
            protected.add(row['batch_id'])

        rows = self.db.execute(
            '''SELECT b.id, b.status, b.created, st.updated, st.finished
               FROM batches b
               LEFT JOIN state_times st ON st.entity = 'batch:' || b.id'''
        ).fetchall()
        latest_published = max(((float(row['finished'] or row['updated'] or row['created'] or 0.0), row['id'])
                                for row in rows if row['status'] == 'published'), default=None)
        if latest_published and max(0.0, now - latest_published[0]) <= RECENT_PUBLISHED_PROTECT_SECONDS:
            protected.add(latest_published[1])

        known_ids = set()
        candidates = []
        for row in rows:
            batch_id = row['id']
            known_ids.add(batch_id)
            if row['status'] not in TERMINAL or batch_id in protected:
                protected.add(batch_id)
                continue
            ts = row['finished'] or row['updated'] or row['created'] or 0.0
            age = max(0.0, now - float(ts))
            if row['status'] == 'verified' and age <= max_age_seconds:
                protected.add(batch_id)
                continue
            batch_path = batches_dir / batch_id
            has_dir = batch_path.is_dir() and not batch_path.is_symlink()
            if has_dir:
                candidates.append((float(ts), batch_id, age))

        candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
        to_prune = []
        kept_batches = len(protected)
        for index, (_ts, batch_id, age) in enumerate(candidates):
            if index >= keep_recent or age > max_age_seconds:
                to_prune.append(batch_id)
            else:
                kept_batches += 1

        pruned_batches = []
        removed_logs = 0
        if to_prune and not dry_run:
            with self.transaction():
                for batch_id in to_prune:
                    self.db.execute('DELETE FROM results WHERE batch_id=?', (batch_id,))
        for batch_id in to_prune:
            batch_path = batches_dir / batch_id
            if not dry_run:
                if batch_path.is_dir() and not batch_path.is_symlink():
                    shutil.rmtree(batch_path, ignore_errors=True)
                if logs_dir.is_dir():
                    for log_file in logs_dir.glob(f'{batch_id}-*'):
                        try:
                            if not log_file.is_symlink():
                                log_file.unlink()
                                removed_logs += 1
                        except OSError:
                            pass
            else:
                if logs_dir.is_dir():
                    removed_logs += sum(1 for log_file in logs_dir.glob(f'{batch_id}-*') if not log_file.is_symlink())
            pruned_batches.append(batch_id)

        pruned_orphans = []
        if batches_dir.is_dir():
            for entry in sorted(batches_dir.iterdir()):
                if entry.name in known_ids or entry.is_symlink() or not entry.is_dir():
                    continue
                try:
                    age = max(0.0, now - entry.stat().st_mtime)
                except OSError:
                    continue
                if age > ORPHAN_BATCH_GRACE_SECONDS:
                    if not dry_run:
                        shutil.rmtree(entry, ignore_errors=True)
                    pruned_orphans.append(entry.name)

        return {
            'pruned_batches': pruned_batches,
            'pruned_orphans': pruned_orphans,
            'removed_logs': removed_logs,
            'kept_batches': kept_batches,
            'dry_run': bool(dry_run),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state-dir', default='.build/verification')
    sub = parser.add_subparsers(dest='command', required=True)
    submit = sub.add_parser('submit')
    submit.add_argument('--task', required=True, help='JSON task object')
    status = sub.add_parser('status')
    status.add_argument('id', nargs='?')
    cancel = sub.add_parser('cancel')
    cancel.add_argument('id')
    sub.add_parser('plan')
    sub.add_parser('recover')
    args = parser.parse_args()
    queue = VerificationQueue(args.state_dir)
    try:
        if args.command == 'submit': result = queue.submit(json.loads(args.task))
        elif args.command == 'status': result = queue.status(args.id)
        elif args.command == 'cancel': result = queue.cancel(args.id)
        elif args.command == 'plan': result = queue.plan_batch()
        else: result = queue.recover()
        print(json.dumps(queue.projection() if args.command == 'status' and args.id is None else result, sort_keys=True))
    finally:
        queue.close()


if __name__ == '__main__':
    main()
