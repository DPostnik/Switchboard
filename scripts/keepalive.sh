#!/bin/zsh
# Run by the launchd job of install-keepalive.sh: opens Switchboard when its process is gone
# (a crash, or a self-restart whose helper gave up). An open app is left alone.
APP="$(cd "$(dirname "$0")/.." && pwd)/build/Switchboard.app"
BINARY="$APP/Contents/MacOS/Switchboard"
/usr/bin/pgrep -f "^$BINARY" >/dev/null && exit 0
# The bundle is being replaced by an install: the next run opens it.
[[ -x "$BINARY" ]] || exit 0
echo "$(date '+%F %T') Switchboard was not running; opening it"
/usr/bin/open -g "$APP"
