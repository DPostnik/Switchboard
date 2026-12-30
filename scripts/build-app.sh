#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
# Names and stable identifiers come from app-identity.json.
app_name="$(python3 -B scripts/app_identity.py --get display.name)"
executable_name="$(python3 -B scripts/app_identity.py --get display.executableName)"
bundle_name="$(python3 -B scripts/app_identity.py --get display.bundleName)"
bundle_id="$(python3 -B scripts/app_identity.py --get stableIds.bundleId)"
product_name="$(python3 -B scripts/app_identity.py --get stableIds.swiftProductName)"
python3 scripts/swift-task.py build --app-build "$@"
# Release identity: the release in VERSION plus a patch step per commit; the commit count is the build number.
# Read after the Swift build and kept out of its inputs, so a new version never recompiles anything.
version="$(python3 -B scripts/app-version.py)"
build="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
commit="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
dirty=false
if [[ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]]; then dirty=true; fi
zsh scripts/build-icon.sh
staging="$(mktemp -d "$PWD/build/app-stage.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/$bundle_name"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp -c ".build/local-build/$product_name" "$app/Contents/MacOS/$executable_name" 2>/dev/null || cp ".build/local-build/$product_name" "$app/Contents/MacOS/$executable_name"
python3 - .build/local-build/build-info.json "$app/Contents/Resources/build-info.json" "$version" "$build" "$commit" "$dirty" <<'PY'
import json, sys
source, target, version, build, commit, dirty = sys.argv[1:]
record = json.load(open(source))
record.update(version=version, build=int(build), commit=commit, dirty=dirty == 'true')
json.dump(record, open(target, 'w'), indent=2)
PY
cp Assets/AppIcon/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
mkdir -p "$app/Contents/Resources/Mermaid"
cp Assets/Mermaid/mermaid.min.js "$app/Contents/Resources/Mermaid/mermaid.min.js"
# The app accent (NSAccentColorName) tints native menu highlights, focus rings, list selection and text selection.
# actool ships only with Xcode; without it the app keeps the system accent.
accent_key=""
if xcrun --find actool >/dev/null 2>&1; then
  xcrun actool Assets/Accent.xcassets --compile "$app/Contents/Resources" --platform macosx \
    --minimum-deployment-target 14.0 --output-format human-readable-text >/dev/null
  accent_key="<key>NSAccentColorName</key><string>AccentColor</string>"
else
  echo "warning: actool not found; building without the app accent colour" >&2
fi
mkdir -p "$app/Contents/Resources/ChatDirectoryRuntime"
cp ChatDirectoryRuntime/*.py "$app/Contents/Resources/ChatDirectoryRuntime/"
mkdir -p "$app/Contents/Resources/MailRuntime"
cp MailRuntime/server.py "$app/Contents/Resources/MailRuntime/"
mkdir -p "$app/Contents/Resources/FunesRuntime"
cp FunesRuntime/{server.py,install.py,runtime.lock.json,README.md} "$app/Contents/Resources/FunesRuntime/"
mkdir -p "$app/Contents/Resources/BrowserRuntime"
cp BrowserRuntime/{server.py,broker.py,assist.py,transport.py,chrome_host.py,profiles.py,cdp.py,page_input.py,install.py,cards.js,page_read.js,page_tree.js,runtime.lock.json,README.md} "$app/Contents/Resources/BrowserRuntime/"
mkdir -p "$app/Contents/Resources/SandboxRuntime"
cp SandboxRuntime/{mcp_host.py,mcp_relay.py,README.md} "$app/Contents/Resources/SandboxRuntime/"
# The pinned nono helper (checksum, arm64 and vendor signature verified; the app verifies again before each use).
python3 scripts/prepare-nono.py "$app/Contents/Helpers" --resources "$app/Contents/Resources/NonoRuntime"
mkdir -p "$app/Contents/Resources/UserChromeRuntime" "$app/Contents/Resources/UserChromeExtension"
cp UserChromeRuntime/server.py "$app/Contents/Resources/UserChromeRuntime/"
cp UserChromeExtension/{manifest.json,worker.js,controller.js,page.js,popup.html,popup.js,popup.css} "$app/Contents/Resources/UserChromeExtension/"
cp -R UserChromeExtension/_locales "$app/Contents/Resources/UserChromeExtension/"
/bin/sh -n WatchdogRuntime/switchboard-watchdog.sh
cp WatchdogRuntime/switchboard-watchdog.sh "$app/Contents/Resources/"
cp guides/permissions/protected-paths.json "$app/Contents/Resources/"
cp -R Skills "$app/Contents/Resources/Skills"
cp -R .agents/skills/cross-review "$app/Contents/Resources/Skills/"
# The Direct Tailscale server serves only this copy of the web app. Repository `Web/dist` counts only when its
# `web-build-info.json` names the current web sources; otherwise the copy of an earlier app build is kept.
python3 -B - "$app/Contents/Resources/WebDist" "build/.pending/$bundle_name/Contents/Resources/WebDist" "build/$bundle_name/Contents/Resources/WebDist" <<'WEBDIST'
import hashlib
import json
from pathlib import Path
import shutil
import sys

target, pending, installed = map(Path, sys.argv[1:])
web, dist, stamp = Path('Web'), Path('Web/dist'), 'web-build-info.json'


def source_hash():
    """`webSourceHash`: SHA-256 over "<path>\\0<SHA-256 of the file, hex>\\n" for each web source, sorted by path."""
    files = {web / name for name in ('index.html', 'package.json', 'package-lock.json')}
    files.update(web.glob('tsconfig*.json'), web.glob('vite.config.*'), (web / 'public').rglob('*'), (web / 'src').rglob('*'))
    names = sorted(path.as_posix().encode() for path in files if path.is_file() and path.name != '.DS_Store')
    lines = (name + b'\0' + hashlib.sha256(Path(name.decode()).read_bytes()).hexdigest().encode() + b'\n' for name in names)
    return hashlib.sha256(b''.join(lines)).hexdigest()


def usable(folder):
    # A link could publish a file from outside the folder.
    return (folder / 'index.html').is_file() and not folder.is_symlink() and not any(path.is_symlink() for path in folder.rglob('*'))


def is_current(folder):
    try:
        info = json.loads((folder / stamp).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return False
    return isinstance(info, dict) and info.get('webSourceHash') == source_hash()


def built_at(folder):
    # `copytree` keeps modification times, so this is the time of the web build, not of the app build.
    path = folder / stamp
    return (path if path.is_file() else folder / 'index.html').stat().st_mtime


if usable(dist) and is_current(dist):
    source = dist
else:
    kept = [folder for folder in (installed, pending) if usable(folder)]
    source = max(kept, key=built_at) if kept else None  # On a tie `max` returns the first: the installed app.
if source:
    shutil.copytree(source, target)
    print(f'WebDist: {source}')
else:
    print('warning: no current Web/dist and no earlier WebDist; building without the web app', file=sys.stderr)
WEBDIST
# MCP servers run under /usr/bin/python3; a source it cannot read breaks every chat at startup.
# Parse every ChatDirectoryRuntime module under /usr/bin/python3 -B, verify server.py under -I -B
# with both --help and a stdin JSON-RPC initialize + tools/list round-trip, start the two host command-line tools,
# and assert no __pycache__ is created.
/usr/bin/python3 -B - "$app/Contents/Resources/ChatDirectoryRuntime" <<'PY'
import ast
import json
import pathlib
import subprocess
import sys

runtime_dir = pathlib.Path(sys.argv[1])
py_files = sorted(runtime_dir.glob("*.py"))
if not py_files:
    sys.exit("error: no ChatDirectoryRuntime/*.py files staged in bundle")
for path in py_files:
    ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
server = runtime_dir / "server.py"
subprocess.run(["/usr/bin/python3", "-I", "-B", str(server), "--help"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, check=True)
requests = (
    json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}) + "\n"
    + json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}) + "\n"
)
proc = subprocess.run(["/usr/bin/python3", "-I", "-B", str(server)], input=requests, text=True, capture_output=True, check=True)
replies = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
if len(replies) != 2 or replies[0].get("id") != 1 or "tools" not in (replies[1].get("result") or {}):
    sys.exit("error: ChatDirectoryRuntime/server.py JSON-RPC round-trip failed")
for name, *arguments in (("host_resources.py", "show", "--json"), ("host_locks.py", "--help")):
    subprocess.run(["/usr/bin/python3", "-I", "-B", str(runtime_dir / name), *arguments], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, check=True)
if list(runtime_dir.rglob("__pycache__")) or list(runtime_dir.rglob("*.pyc")):
    sys.exit("error: bytecode artifacts created in staged ChatDirectoryRuntime")
PY
# Run each remaining entry script: Python 3.9's file reader rejects some long non-ASCII lines that py_compile accepts.
for script in MailRuntime/server.py FunesRuntime/server.py FunesRuntime/install.py BrowserRuntime/server.py BrowserRuntime/broker.py UserChromeRuntime/server.py SandboxRuntime/mcp_host.py; do
  if ! /usr/bin/python3 -B "$app/Contents/Resources/$script" --help </dev/null >/dev/null; then
    echo "error: /usr/bin/python3 cannot start $script" >&2
    exit 1
  fi
done
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$app_name</string>
<key>CFBundleDisplayName</key><string>$app_name</string>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleExecutable</key><string>$executable_name</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>NSHumanReadableCopyright</key><string>© 2026 Daniil Postnik. MIT License.</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleLocalizations</key><array><string>ru</string><string>en</string></array>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
<key>NSHighResolutionCapable</key><true/>
<key>SwitchboardStagedRestart</key><true/>
<key>NSMicrophoneUsageDescription</key><string>$app_name записывает голос только во время диктовки в поле сообщения. / $app_name records your voice only while you dictate into the message field.</string>
$accent_key
<key>UTExportedTypeDeclarations</key><array><dict>
<key>UTTypeIdentifier</key><string>$bundle_id.project-order</string>
<key>UTTypeDescription</key><string>$app_name project order</string>
<key>UTTypeConformsTo</key><array><string>public.data</string></array>
</dict><dict>
<key>UTTypeIdentifier</key><string>$bundle_id.chat-order</string>
<key>UTTypeConformsTo</key><array><string>public.data</string></array>
</dict></array>
</dict></plist>
PLIST
# A stable identity keeps the designated requirement unchanged across builds, so macOS
# privacy grants (Screen Recording, Accessibility, Keychain "Always Allow") survive rebuilds.
# Ad-hoc signatures pin grants to the cdhash, which changes on every build.
identity="${SWITCHBOARD_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  identity="$(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2; exit}')"
fi
if [[ -n "$identity" && "$identity" != "-" ]]; then
  codesign --force --timestamp=none --sign "$identity" "$app"
else
  print -u2 "warning: no Apple Development identity; signing ad-hoc, so macOS privacy grants reset on every build"
  codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
python3 -B - "$app" "$version ($build, $commit)" <<'PY'
from pathlib import Path
import ctypes
import os
import plistlib
import shutil
import subprocess
import sys
import time
import uuid

sys.path.insert(0, 'scripts')
from app_identity import DISPLAY

BUNDLE, EXECUTABLE = DISPLAY['bundleName'], DISPLAY['executableName']
staged = Path(sys.argv[1])
destination = Path('build') / BUNDLE
# A running app keeps its replaced bundle until it exits: system services (actool,
# the open panel, TCC) validate the host's code signature from disk and fail with
# EPERM or hang once the running bundle is moved or overwritten in place.
replaced = Path('build/.replaced')
pending_dir = Path('build/.pending')
pending = pending_dir / BUNDLE
backup = replaced / f'{EXECUTABLE}-{time.time_ns()}.app'

def running_executables():
    # Not pgrep: it skips its own ancestors, and agents run this script under Switchboard. Not ps: it is setuid and
    # cannot run under the external boundary. libproc lists every process in both cases.
    libproc = ctypes.CDLL('/usr/lib/libproc.dylib')
    count = libproc.proc_listallpids(None, 0)
    if count <= 0:
        raise OSError('process list unavailable')
    pids = (ctypes.c_int * (count + 256))()
    count = libproc.proc_listallpids(pids, ctypes.sizeof(pids))
    if count <= 0:
        raise OSError('process list unavailable')
    paths = set()
    for pid in pids[:count]:
        buffer = ctypes.create_string_buffer(4096)
        if libproc.proc_pidpath(pid, buffer, len(buffer)) > 0:
            paths.add(os.path.realpath(buffer.value.decode()))
    return paths

def is_watchdog_backup(bundle):
    # The watchdog names its backup after the boot nonce, a UUID, and may still need it to undo a failed start.
    # `AutonomyWatchdog.sweep` deletes the old ones.
    prefix = EXECUTABLE + '-'
    if not (bundle.name.startswith(prefix) and bundle.suffix == '.app'):
        return False
    nonce = bundle.stem[len(prefix):]
    try:
        return str(uuid.UUID(nonce)) == nonce.lower()
    except ValueError:
        return False

def supports_staged_restart(bundle):
    plist = bundle / 'Contents/Info.plist'
    if not plist.is_file():
        return False
    try:
        return plistlib.loads(plist.read_bytes()).get('SwitchboardStagedRestart') is True
    except Exception:
        return False

try:
    in_use = running_executables()
except OSError as error:
    print(f'Kept replaced bundles: {error}')
    in_use = None

dest_exec = destination / 'Contents/MacOS' / EXECUTABLE
if (in_use is not None and dest_exec.is_file()
        and os.path.realpath(dest_exec) in in_use
        and supports_staged_restart(destination)):
    pending_dir.mkdir(parents=True, exist_ok=True)
    stale_pending = pending_dir / f'.previous-{time.time_ns()}.app'
    if pending.exists() or pending.is_symlink():
        pending.rename(stale_pending)
    try:
        staged.rename(pending)
    except BaseException:
        if stale_pending.exists() or stale_pending.is_symlink():
            stale_pending.rename(pending)
        raise
    if stale_pending.exists():
        shutil.rmtree(stale_pending, ignore_errors=True)
    print(f'Staged for restart: {pending.resolve()} (version {sys.argv[2]})')
    print('Quit or restart the running app to promote and load this build.')
else:
    if destination.exists():
        replaced.mkdir(parents=True, exist_ok=True)
        destination.rename(backup)
    try:
        staged.rename(destination)
    except BaseException:
        if backup.exists():
            backup.rename(destination)
        raise
    if pending.exists():
        shutil.rmtree(pending, ignore_errors=True)
    print(f'Updated: {destination.resolve()} (version {sys.argv[2]})')
    print('Quit the running app with Cmd+Q and reopen it to load this build.')

if replaced.exists() and in_use is not None:
    for bundle in replaced.iterdir():
        if is_watchdog_backup(bundle):
            continue
        prefix = os.path.realpath(bundle) + os.sep
        if not any(path.startswith(prefix) for path in in_use):
            shutil.rmtree(bundle, ignore_errors=True)
PY
