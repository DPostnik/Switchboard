#!/bin/zsh
# Builds, signs and verifies build/SwitchboardBridge.app, the menu-bar helper for the MacBook.
# Usage: zsh scripts/build-bridge.sh [--release] [--direct]
set -euo pipefail
cd "$(dirname "$0")/.."
for argument in "$@"; do
  case "$argument" in
    -h|--help) print "usage: zsh scripts/build-bridge.sh [--release] [--direct]"; exit 0 ;;
    --release|--direct) ;;
    *) print -u2 "error: unknown argument: ${(q+)argument}"; exit 2 ;;
  esac
done
bridge_name="SwitchboardBridge"
bundle_id="$(python3 -B scripts/app_identity.py --get stableIds.bundleId).bridge"
python3 scripts/swift-task.py build --product "$bridge_name" "$@"
version="$(python3 -B scripts/app-version.py)"
build="$(git rev-list --count HEAD 2>/dev/null || echo 0)"
commit="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
dirty=false
if [[ -n "$(git status --porcelain --untracked-files=no 2>/dev/null)" ]]; then dirty=true; fi
mkdir -p build
destination="$PWD/build/$bridge_name.app"
staging="$(mktemp -d "$PWD/build/bridge-stage.XXXXXX")"
cleanup() {
  # An interrupted swap puts the previous bundle back.
  if [[ -d "$staging/previous.app" && ! -e "$destination" ]]; then mv "$staging/previous.app" "$destination" || return; fi
  rm -rf "$staging"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
app="$staging/$bridge_name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp ".build/local-build/$bridge_name" "$app/Contents/MacOS/$bridge_name"
cp Assets/AppIcon/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
python3 -B - .build/local-build/bridge-build-info.json "$app/Contents/Resources/bridge-build-info.json" "$version" "$build" "$commit" "$dirty" <<'PY'
import json, sys
source, target, version, build, commit, dirty = sys.argv[1:]
with open(source) as handle:
    record = json.load(handle)
record.update(version=version, build=int(build), commit=commit, dirty=dirty == 'true')
with open(target, 'w') as handle:
    json.dump(record, handle, indent=2)
PY
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Switchboard Bridge</string>
<key>CFBundleDisplayName</key><string>Switchboard Bridge</string>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleExecutable</key><string>$bridge_name</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>$build</string>
<key>NSHumanReadableCopyright</key><string>© 2026 Daniil Postnik. MIT License.</string>
<key>CFBundleDevelopmentRegion</key><string>ru</string>
<key>CFBundleLocalizations</key><array><string>ru</string><string>en</string></array>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>CFBundleURLTypes</key><array><dict>
<key>CFBundleURLName</key><string>$bundle_id</string>
<key>CFBundleURLSchemes</key><array><string>switchboard</string></array>
</dict></array>
</dict></plist>
PLIST
plutil -lint -s "$app/Contents/Info.plist"
identity="${SWITCHBOARD_SIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
  identity="$(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2; exit}')"
fi
if [[ -n "$identity" && "$identity" != "-" ]]; then
  codesign --force --timestamp=none --sign "$identity" "$app"
else
  print -u2 "warning: no Apple Development identity; signing ad-hoc, so macOS grants on the MacBook reset on every build"
  codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
if [[ -e "$destination" ]]; then mv "$destination" "$staging/previous.app"; fi
mv "$app" "$destination"
print "Built: $destination (version $version ($build, $commit))"
