#!/bin/zsh
# Install (or with --uninstall remove) a launchd job that reopens Switchboard when it is not running.
# For days away from the Mac, when the phone is the only way in: without it a crash ends remote access.
# While it is installed, quitting the app (Cmd+Q) is undone within three minutes; uninstall it to keep the app closed.
# It cannot help before login: after a reboot with FileVault the Mac waits at the password screen.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
LABEL=local.daniil.switchboard.keepalive
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/Switchboard/keepalive.log"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
if [[ "${1:-}" == --uninstall ]]; then rm -f "$PLIST"; echo "Removed $LABEL"; exit 0; fi
mkdir -p "${PLIST:h}" "${LOG:h}"
cat >"$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/zsh</string><string>$REPO/scripts/keepalive.sh</string></array>
  <key>StartInterval</key><integer>180</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
PLIST
plutil -lint "$PLIST" >/dev/null
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed $LABEL: checks every 3 minutes. Log: $LOG. Remove: zsh scripts/install-keepalive.sh --uninstall"
