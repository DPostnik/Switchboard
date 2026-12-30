#!/bin/zsh
# Installs or upgrades SwitchboardBridge.app on this MacBook from the Mac Studio over SSH. Standalone: it needs no
# repository on the MacBook. Files that arrive over SSH get no quarantine flag, so Gatekeeper does not block them.
set -euo pipefail

bundle="SwitchboardBridge.app"
bundle_id="local.daniil.switchboard.bridge"
applications="/Applications"
destination="$applications/$bundle"
remote_app="Public/self-projects/switchboard/build/$bundle"

usage() {
  cat <<USAGE
usage: zsh install-bridge-from-studio.sh [user@]host [remote-app-path]

  host             SSH name of the Mac Studio, for example its Tailscale name
  remote-app-path  $bundle on the Mac Studio, absolute or relative to its home folder
                   (default: $remote_app)

Build the bridge on the Mac Studio first: zsh scripts/build-bridge.sh --release
USAGE
}
fail() { print -u2 -r -- "error: $1"; exit "${2:-1}"; }

for argument in "$@"; do
  case "$argument" in -h|--help) usage; exit 0 ;; esac
  # Control characters could forge terminal output or end the remote command early.
  if [[ "$argument" == *[[:cntrl:]]* ]]; then fail "arguments must not contain control characters" 2; fi
done
if (( $# < 1 || $# > 2 )); then usage >&2; exit 2; fi
host="$1"
remote_app="${2:-$remote_app}"
remote_app="${remote_app%/}"
if [[ "$host" == -* || "$host" == *[^A-Za-z0-9._@:%-]* || -z "$host" ]]; then fail "invalid SSH host" 2; fi
# The path goes into single quotes in the remote shell, which may be zsh, bash or fish.
if [[ "$remote_app" == -* || "$remote_app" == *[\'\\]* ]]; then fail "the remote path must not start with - or contain quotes or backslashes" 2; fi
if [[ "${remote_app:t}" != "$bundle" ]]; then fail "the remote path must end with $bundle" 2; fi
if [[ -L "$destination" ]]; then fail "$destination is a symbolic link; remove it first"; fi

# In /Applications, so the swap below is a rename on one volume.
staging="$(mktemp -d "$applications/.switchboard-bridge.XXXXXX")" || fail "cannot write to $applications"
was_running=false
cleanup() {
  if [[ -d "$staging/previous.app" && ! -e "$destination" ]]; then
    if ! mv "$staging/previous.app" "$destination"; then
      print -u2 "error: the previous bridge could not be restored; it is in $staging/previous.app"
      return
    fi
    print -u2 "The previous bridge was restored."
    if [[ "$was_running" == true ]]; then open -a "$destination" || true; fi
  fi
  rm -rf "$staging"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

print "Copying $bundle from $host..."
mkdir "$staging/new"
ssh -o ConnectTimeout=15 -- "$host" "/usr/bin/env COPYFILE_DISABLE=1 /usr/bin/tar -C '${remote_app:h}' -cf - '$bundle'" \
  | /usr/bin/tar -C "$staging/new" -xpf - || fail "the copy failed; check the SSH connection and that the bridge is built on the Mac Studio"
app="$staging/new/$bundle"
if [[ ! -d "$app" || -L "$app" ]]; then fail "the copy does not contain $bundle"; fi
codesign --verify --deep --strict "$app" || fail "the signature of the copied bridge is not valid"
if [[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")" != "$bundle_id" ]]; then
  fail "the copied app is not Switchboard Bridge"
fi

# By full path: `pgrep -x` compares at most 16 characters of a process name.
running() { pgrep -U "$UID" -f "^${destination//./\\.}/Contents/MacOS/" >/dev/null; }
wait_for_exit() {
  repeat $1; do
    if ! running; then return 0; fi
    sleep 0.5
  done
  ! running
}
if running; then
  was_running=true
  print "Quitting the running bridge..."
  osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
  if ! wait_for_exit 20; then
    pkill -TERM -U "$UID" -f "^${destination//./\\.}/Contents/MacOS/" || true
    wait_for_exit 10 || fail "the running bridge did not quit; quit it from the menu bar and try again"
  fi
fi

if [[ -e "$destination" ]]; then mv "$destination" "$staging/previous.app"; fi
mv "$app" "$destination" || fail "the new bridge could not be installed"
print "Installed: $destination (version $(plutil -extract CFBundleShortVersionString raw -o - "$destination/Contents/Info.plist"))"
open -a "$destination"
