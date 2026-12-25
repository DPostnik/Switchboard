#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
bundle="$(python3 -B scripts/app_identity.py --get display.bundleName)"
executable="$(python3 -B scripts/app_identity.py --get display.executableName)"
exec "build/$bundle/Contents/MacOS/$executable" --request-restart
