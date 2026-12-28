#!/bin/sh
# Installs a staged build after the running app exits, and puts the previous build and its data back when the new one
# does not start. Runs as its own launchd job. The journal makes every step repeatable after an interruption.
main() {
    set -u
    PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
    caller_umask=$(umask)
    umask 077

    protocol= nonce= old_pid= bundle= backup_bundle= pending_bundle= snapshot_dir= watchdog_dir= data_dir= quarantine_dir=
    expected_sha= expected_team= expected_cdhash= recover_journal=
    old_pid_timeout=120 attempt_timeout=45 sleep_jump_threshold=5
    skip_codesign=0 clock_cmd= tick_cmd= kill_after_phase=
    ips_dir="${HOME:-}/Library/Logs/DiagnosticReports"
    while [ $# -gt 0 ]; do
        if [ "$1" = --skip-codesign ]; then skip_codesign=1; shift; continue; fi
        [ $# -ge 2 ] || usage "missing value for $1"
        case $1 in
            --protocol-version) protocol=$2 ;;
            --boot-nonce) nonce=$2 ;;
            --old-pid) old_pid=$2 ;;
            --bundle) bundle=$2 ;;
            --backup-bundle) backup_bundle=$2 ;;
            --pending-bundle) pending_bundle=$2 ;;
            --snapshot-dir) snapshot_dir=$2 ;;
            --watchdog-dir) watchdog_dir=$2 ;;
            --data-dir) data_dir=$2 ;;
            --quarantine-dir) quarantine_dir=$2 ;;
            --expected-bundle-sha256) expected_sha=$2 ;;
            --expected-team-id) expected_team=$2 ;;
            --expected-cdhash) expected_cdhash=$2 ;;
            --recover-journal) recover_journal=$2 ;;
            --old-pid-timeout) old_pid_timeout=$2 ;;
            --attempt-timeout) attempt_timeout=$2 ;;
            --sleep-jump-threshold) sleep_jump_threshold=$2 ;;
            --ips-dir) ips_dir=$2 ;;
            --clock-cmd) clock_cmd=$2 ;;
            --tick-cmd) tick_cmd=$2 ;;
            --kill-after-phase) kill_after_phase=$2 ;;
            *) usage "unknown option $1" ;;
        esac
        shift 2
    done
    [ "$protocol" = 1 ] || usage "unsupported protocol version"
    for value in "$old_pid_timeout" "$attempt_timeout" "$sleep_jump_threshold"; do is_number "$value" || usage "not a number: $value"; done

    if [ -n "$recover_journal" ]; then
        journal=$recover_journal
        [ "$(journal_get protocol_version)" = 1 ] || usage "unreadable journal"
        nonce=$(journal_get boot_nonce)
        bundle=$(journal_get bundle)
        backup_bundle=$(journal_get backup_bundle)
        pending_bundle=$(journal_get pending_bundle)
        snapshot_dir=$(journal_get snapshot_dir)
        watchdog_dir=$(journal_get watchdog_dir)
        data_dir=$(journal_get data_dir)
        quarantine_dir=$(journal_get quarantine_dir)
    else
        is_number "$old_pid" && [ "$old_pid" -gt 1 ] || usage "invalid --old-pid"
        [ -n "$expected_sha" ] || usage "missing --expected-bundle-sha256"
        if [ "$skip_codesign" = 0 ]; then
            [ -n "$expected_team" ] && [ -n "$expected_cdhash" ] || usage "missing signature expectations"
        fi
    fi
    case $nonce in '' | *[!A-Za-z0-9-]*) usage "invalid boot nonce" ;; esac
    for value in "$bundle" "$backup_bundle" "$pending_bundle" "$snapshot_dir" "$watchdog_dir" "$data_dir" "$quarantine_dir"; do
        case $value in *[!/]*) ;; *) usage "missing path" ;; esac
        case $value in /*) ;; *) usage "not an absolute path: $value" ;; esac
        case $value/ in */../*) usage "path with ..: $value" ;; esac
    done
    for value in "$bundle" "$backup_bundle" "$pending_bundle"; do
        case $value in *.app) ;; *) usage "not an app bundle: $value" ;; esac
    done
    journal=$watchdog_dir/journal-$nonce.json
    report=$watchdog_dir/rollback-report.json
    executable=$bundle/Contents/MacOS/Switchboard
    quarantined_bundle=$quarantine_dir/Switchboard-$nonce.app
    failed_state=$watchdog_dir/failed-state-$nonce
    clean_quit=$watchdog_dir/clean-quit-$nonce
    cancelled=$watchdog_dir/cancel-$nonce
    child_pid=

    mkdir -p "$watchdog_dir" </dev/null || exit 1
    # The lock lives as long as descriptor 9 of this shell; launched apps must not inherit it.
    exec 9>>"$watchdog_dir/watchdog.lock" || exit 1
    /usr/bin/python3 -I -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' </dev/null >/dev/null 2>&1 || {
        printf '%s\n' "another watchdog is running" >&2; exit 75
    }

    # launchd starts a submitted job again when it was killed, so a journal past the first phase means "resume".
    phase=
    if exists "$journal"; then phase=$(journal_get phase) || { printf '%s\n' "unreadable journal" >&2; finish 1; }; fi
    if [ -n "$recover_journal" ] || { [ -n "$phase" ] && [ "$phase" != waiting_old_pid ]; }; then recover; fi
    promote
}

usage() { printf 'switchboard-watchdog: %s\n' "$1" >&2; exit 64; }
is_number() { case $1 in '' | *[!0-9]*) return 1 ;; esac; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }

# Ends the watchdog. Removing the launchd job stops launchd from starting it again.
finish() {
    case ${XPC_SERVICE_NAME:-} in
        *".watchdog.$nonce") /bin/launchctl remove "$XPC_SERVICE_NAME" </dev/null >/dev/null 2>&1 ;;
    esac
    exit "$1"
}

# Test hook: dies like a killed process, right after a step.
crash_point() { if [ "$kill_after_phase" = "$1" ]; then kill -KILL $$; fi; }

# --- JSON files ---

# json_merge FILE KEY VALUE...: merges the values into the object in FILE and replaces the file durably.
json_merge() {
    /usr/bin/python3 -I -c '
import json, os, sys
path, pairs = sys.argv[1], sys.argv[2:]
numbers = {"protocol_version", "old_pid", "child_pid", "attempt", "timestamp"}
try:
    with open(path, encoding="utf-8") as file: value = json.load(file)
except FileNotFoundError: value = {}
for key, text in zip(pairs[::2], pairs[1::2]):
    value[key] = None if text == "" else int(text) if key in numbers else text
partial = path + ".partial"
descriptor = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
with os.fdopen(descriptor, "w", encoding="utf-8") as file:
    json.dump(value, file, ensure_ascii=False, sort_keys=True)
    file.flush(); os.fsync(file.fileno())
os.replace(partial, path)
folder = os.open(os.path.dirname(path), os.O_RDONLY)
os.fsync(folder); os.close(folder)
' "$@" </dev/null
}

journal_get() {
    /usr/bin/python3 -I -c '
import json, os, stat, sys
descriptor = os.open(sys.argv[1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
info = os.fstat(descriptor)
if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid(): sys.exit(1)
with os.fdopen(descriptor, encoding="utf-8") as file: value = json.load(file).get(sys.argv[2])
sys.stdout.reconfigure(encoding="utf-8")
print("" if value is None else value)
' "$journal" "$1" </dev/null 2>/dev/null
}

set_phase() {
    new_phase=$1; shift
    json_merge "$journal" protocol_version 1 boot_nonce "$nonce" phase "$new_phase" bundle "$bundle" backup_bundle "$backup_bundle" \
        pending_bundle "$pending_bundle" snapshot_dir "$snapshot_dir" watchdog_dir "$watchdog_dir" data_dir "$data_dir" \
        quarantine_dir "$quarantine_dir" "$@" || return 1
    crash_point "$new_phase"
}

# write_report REASON [FAILED_STATE_DIR]: only the name of the crash report is stored; the app reads and redacts the file.
write_report() {
    ips=$(/usr/bin/python3 -I -c '
import os, sys
found = []
for entry in os.scandir(sys.argv[1]):
    if entry.name.startswith("Switchboard") and entry.name.endswith(".ips") and entry.is_file(follow_symlinks=False):
        found.append((entry.stat(follow_symlinks=False).st_mtime_ns, entry.name))
if found: print(max(found)[1])
' "$ips_dir" </dev/null 2>/dev/null) || ips=
    rm -f "$report" </dev/null
    json_merge "$report" reason "$1" boot_nonce "$nonce" failed_state_dir "${2:-}" timestamp "$(now)" ips "$ips"
}

# --- Time that the Mac was awake ---

now() {
    if [ -n "$clock_cmd" ]; then seconds=$(/bin/sh -c "$clock_cmd" </dev/null); else seconds=$(/bin/date +%s </dev/null); fi
    seconds=${seconds%%.*}
    is_number "$seconds" || seconds=$(/bin/date +%s </dev/null)
    printf '%s\n' "$seconds"
}
tick() { if [ -n "$tick_cmd" ]; then /bin/sh -c "$tick_cmd" </dev/null >/dev/null 2>&1; else /bin/sleep 1 </dev/null; fi; }
start_timer() { awake=0; previous=$(now); }
# A long gap between two ticks means that the Mac slept; it does not count. A clock set back counts as one second.
advance_timer() {
    tick
    current=$(now); delta=$((current - previous)); previous=$current
    if [ "$delta" -gt "$sleep_jump_threshold" ]; then return 0; fi
    if [ "$delta" -lt 1 ]; then delta=1; fi
    awake=$((awake + delta))
}

# --- Processes ---

# Prints the processes that run the bundle's executable; fails when that cannot be known.
live_pids() {
    /usr/bin/python3 -I -c '
import ctypes, os, sys
library = ctypes.CDLL("/usr/lib/libproc.dylib")
wanted, buffer = os.fsencode(os.path.realpath(sys.argv[1])), ctypes.create_string_buffer(4096)
def path(pid): return buffer.value if library.proc_pidpath(pid, buffer, 4096) > 0 else None
size = library.proc_listallpids(None, 0) + 256
pids = (ctypes.c_int * size)()
count = library.proc_listallpids(pids, ctypes.sizeof(pids))
if size <= 256 or not 0 < count < size or path(os.getpid()) is None: sys.exit(1)
for pid in pids[:count]:
    if pid > 0 and path(pid) == wanted: print(pid)
' "$executable" </dev/null 2>/dev/null
}
none_alive() { alive=$(live_pids) && [ -z "$alive" ]; }

# `jobs` collects an exited child; otherwise `kill -0` may still find it as a zombie.
is_running() { jobs >/dev/null 2>&1; kill -0 "$1" 2>/dev/null; }

# start_app [ARGUMENT...]: job control gives the app its own process group, because launchd kills the group of a job that ended.
start_app() {
    set -m
    (umask "$caller_umask"; unset XPC_SERVICE_NAME XPC_FLAGS; exec "$executable" "$@") </dev/null >/dev/null 2>&1 9>&- &
    child_pid=$!
    set +m
}

# Stops the process and proves that nothing runs the bundle's executable any more.
stop_app() {
    if is_running "$1"; then
        kill -TERM "$1" 2>/dev/null
        waited=0
        while [ "$waited" -lt 5 ] && is_running "$1"; do tick; waited=$((waited + 1)); done
        if is_running "$1"; then kill -KILL "$1" 2>/dev/null; fi
        # The app may take SIGTERM for a normal quit, which must not end the next attempt.
        rm -f "$clean_quit" </dev/null
    fi
    waited=0
    until none_alive; do
        [ "$waited" -lt 5 ] || return 1
        tick; waited=$((waited + 1))
    done
}

# --- Install ---

discard_pending() { rm -rf "$pending_bundle" </dev/null; rmdir "$(dirname "$pending_bundle")" </dev/null 2>/dev/null; }

# Nothing was swapped: records why and brings the old build back.
abort_and_relaunch() {
    write_report "$1"
    set_phase aborted reason "$1"
    if [ -x "$executable" ]; then start_app; fi
    finish 1
}

# One hash over every entry of the bundle; `AutonomyWatchdog.bundleSHA256` computes the same value.
bundle_sha256() {
    /usr/bin/python3 -I -c '
import hashlib, os, stat, sys
root, entries = os.fsencode(sys.argv[1]), []
if not stat.S_ISDIR(os.lstat(root).st_mode): sys.exit(1)
def walk(folder, prefix):
    for name in os.listdir(folder):
        path, relative = os.path.join(folder, name), prefix + name
        mode = os.lstat(path).st_mode
        if stat.S_ISLNK(mode): entries.append((relative, b"l", os.readlink(path)))
        elif stat.S_ISDIR(mode):
            entries.append((relative, b"d", b"")); walk(path, relative + b"/")
        elif stat.S_ISREG(mode):
            digest = hashlib.sha256()
            with open(path, "rb") as file:
                for chunk in iter(lambda: file.read(1 << 20), b""): digest.update(chunk)
            entries.append((relative, b"x" if mode & 0o111 else b"f", digest.hexdigest().encode()))
        else: sys.exit(1)
walk(root, b"")
total = hashlib.sha256()
for relative, kind, value in sorted(entries): total.update(kind + b"\0" + relative + b"\0" + value + b"\0")
print(total.hexdigest())
' "$1" </dev/null 2>/dev/null
}

# The app took this restart back before anything was swapped. It settles the rest itself, so there is no report and no launch.
stop_if_cancelled() {
    exists "$cancelled" || return 0
    discard_pending
    set_phase aborted reason cancelled
    finish 0
}

pending_is_intact() {
    [ -f "$snapshot_dir/complete.json" ] && [ -s "$snapshot_dir/metadata.sqlite" ] || return 1
    [ -d "$pending_bundle" ] && [ ! -L "$pending_bundle" ] || return 1
    actual=$(bundle_sha256 "$pending_bundle") && [ "$actual" = "$expected_sha" ] || return 1
    [ "$skip_codesign" = 0 ] || return 0
    /usr/bin/codesign --verify --deep --strict "$pending_bundle" </dev/null >/dev/null 2>&1 || return 1
    signature=$(/usr/bin/codesign -dvvv "$pending_bundle" </dev/null 2>&1) || return 1
    [ "$(printf '%s\n' "$signature" | sed -n 's/^TeamIdentifier=//p')" = "$expected_team" ] &&
        [ "$(printf '%s\n' "$signature" | sed -n 's/^CDHash=//p')" = "$expected_cdhash" ]
}

promote() {
    set_phase waiting_old_pid old_pid "$old_pid" || finish 1
    start_timer
    # Another instance of the old build also has the database open, so it must be gone too.
    until ! kill -0 "$old_pid" 2>/dev/null && none_alive; do
        stop_if_cancelled
        if [ "$awake" -ge "$old_pid_timeout" ]; then
            discard_pending
            write_report old_pid_timeout
            set_phase aborted reason old_pid_timeout
            finish 0
        fi
        advance_timer
    done
    stop_if_cancelled
    pending_is_intact || abort_and_relaunch pending_integrity_mismatch
    # `mv` into an existing folder would nest the bundle instead of replacing it.
    if exists "$backup_bundle" || exists "$quarantined_bundle" || [ ! -d "$bundle" ] || [ -L "$bundle" ]; then
        abort_and_relaunch swap_failed
    fi
    mkdir -p "$(dirname "$backup_bundle")" "$quarantine_dir" </dev/null || abort_and_relaunch swap_failed
    set_phase swapping || abort_and_relaunch swap_failed
    # After the phase is stored: either the app reads it, or this sees the mark.
    stop_if_cancelled
    mv "$bundle" "$backup_bundle" </dev/null || abort_and_relaunch swap_failed
    crash_point backup_moved
    if ! mv "$pending_bundle" "$bundle" </dev/null; then
        restore_bundle || rollback_failed
        abort_and_relaunch swap_failed
    fi
    crash_point pending_moved
    rmdir "$(dirname "$pending_bundle")" </dev/null 2>/dev/null
    if ! set_phase launching attempt 1 child_pid ""; then
        restore_bundle || rollback_failed
        abort_and_relaunch swap_failed
    fi
    run_attempts 1 ""
}

# --- Launch attempts ---

# Watches one start of the app and sets `outcome`.
monitor() {
    start_timer
    while :; do
        running=1
        # Read before the markers, so a marker written just before the exit is still seen.
        is_running "$2" || running=0
        if exists "$clean_quit"; then outcome=clean_quit; return; fi
        if exists "$watchdog_dir/health-$nonce-attempt-$1.json"; then outcome=healthy; return; fi
        if [ "$running" = 0 ]; then outcome=crash_loop; return; fi
        if [ "$awake" -ge "$attempt_timeout" ]; then outcome=handshake_timeout; return; fi
        advance_timer
    done
}

# run_attempts FIRST ADOPTED_PID: a resumed watchdog keeps watching the process that its predecessor started.
run_attempts() {
    attempt=$1 adopted=$2
    while [ "$attempt" -le 2 ]; do
        if [ -n "$adopted" ]; then
            child_pid=$adopted; adopted=
        else
            rm -f "$watchdog_dir/boot-pid-$nonce-attempt-$attempt" "$watchdog_dir/health-$nonce-attempt-$attempt.json" </dev/null
            start_app --watchdog-boot-nonce "$nonce" --watchdog-attempt "$attempt"
            set_phase launching attempt "$attempt" child_pid "$child_pid"
        fi
        monitor "$attempt" "$child_pid"
        case $outcome in healthy | clean_quit) set_phase "$outcome"; finish 0 ;; esac
        if ! stop_app "$child_pid"; then
            # Without proof that the app is gone, its database must not be touched.
            write_report unconfirmed_exit
            finish 1
        fi
        attempt=$((attempt + 1))
    done
    roll_back "$outcome"
}

# --- Rollback ---

rollback_failed() { write_report rollback_failed; finish 1; }

restore_bundle() {
    if exists "$backup_bundle"; then
        if exists "$bundle"; then
            exists "$quarantined_bundle" && return 1
            mkdir -p "$quarantine_dir" </dev/null && mv "$bundle" "$quarantined_bundle" </dev/null || return 1
        fi
        crash_point quarantined
        mv "$backup_bundle" "$bundle" </dev/null || return 1
        crash_point bundle_restored
    fi
    [ -d "$bundle" ]
}

restore_state() {
    [ -s "$snapshot_dir/metadata.sqlite" ] && mkdir -p "$failed_state" </dev/null || return 1
    if ! exists "$failed_state/.moved"; then
        for name in metadata.sqlite metadata.sqlite-wal metadata.sqlite-shm scheduled-jobs.json verification-host-state.json; do
            case $name in *.json) [ -f "$snapshot_dir/$name" ] || continue ;; esac
            if exists "$data_dir/$name"; then mv "$data_dir/$name" "$failed_state/$name" </dev/null || return 1; fi
        done
        : >"$failed_state/.moved" || return 1
    fi
    crash_point state_moved
    for name in metadata.sqlite scheduled-jobs.json verification-host-state.json; do
        [ -f "$snapshot_dir/$name" ] || continue
        partial=$data_dir/.$name.restore-$nonce
        cp "$snapshot_dir/$name" "$partial" </dev/null && chmod 0600 "$partial" </dev/null &&
            mv -f "$partial" "$data_dir/$name" </dev/null || return 1
    done
    /bin/sync </dev/null
}

roll_back() {
    # The old build must exist before the broken one is taken away.
    exists "$backup_bundle" || exists "$quarantined_bundle" || rollback_failed
    none_alive || { write_report unconfirmed_exit; finish 1; }
    set_phase rolling_back reason "$1"
    restore_bundle || rollback_failed
    # Without its data the old build would start empty, so it stays closed when the restore fails.
    restore_state || rollback_failed
    write_report "$1" "$failed_state"
    set_phase rolled_back
    start_app
    finish 0
}

recover() {
    case $phase in
        waiting_old_pid)
            # Nothing was swapped, and the old build may still run.
            discard_pending
            write_report interrupted
            set_phase aborted reason interrupted
            finish 0 ;;
        swapping)
            # The new build never ran, so the data is untouched.
            none_alive || { write_report unconfirmed_exit; finish 1; }
            restore_bundle || rollback_failed
            discard_pending
            write_report swap_interrupted
            set_phase rolled_back reason swap_interrupted
            start_app
            finish 0 ;;
        launching)
            attempt=$(journal_get attempt); child_pid=$(journal_get child_pid)
            is_number "$attempt" || attempt=1
            if exists "$clean_quit"; then set_phase clean_quit; finish 0; fi
            if exists "$watchdog_dir/health-$nonce-attempt-$attempt.json"; then set_phase healthy; finish 0; fi
            alive=$(live_pids) || finish 1
            if [ -z "$alive" ]; then run_attempts "$attempt" ""; fi
            # An instance that the watchdog did not start belongs to the user.
            if [ "$alive" = "$child_pid" ]; then run_attempts "$attempt" "$child_pid"; fi
            write_report unconfirmed_exit
            finish 1 ;;
        rolling_back)
            reason=$(journal_get reason)
            roll_back "${reason:-crash_loop}" ;;
        healthy | clean_quit | rolled_back | aborted) finish 0 ;;
        *) printf '%s\n' "unknown journal phase" >&2; finish 1 ;;
    esac
}

main "$@"
