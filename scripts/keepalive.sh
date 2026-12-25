#!/bin/zsh
# Run by the launchd job of install-keepalive.sh: opens Switchboard when its process is gone
# (a crash, or a self-restart whose helper gave up). An open app is left alone.
REPO="$(cd "$(dirname "$0")/.." && pwd)"
bundle="$(python3 -B "$REPO/scripts/app_identity.py" --get display.bundleName)" || exit 1
executable="$(python3 -B "$REPO/scripts/app_identity.py" --get display.executableName)" || exit 1
APP="$REPO/build/$bundle"
BINARY="$APP/Contents/MacOS/$executable"
/usr/bin/pgrep -f "^$BINARY" >/dev/null && exit 0
# The bundle is being replaced by an install: the next run opens it.
[[ -x "$BINARY" ]] || exit 0
echo "$(date '+%F %T') Switchboard was not running; opening it"
/usr/bin/open -g "$APP"
