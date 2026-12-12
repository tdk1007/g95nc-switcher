#!/bin/bash
# Build "G95NC Switcher.app" from the Swift package: the menu bar app plus the g9 CLI, the monitor profiles
# and the icon, with the g95nc:// URL scheme registered.
#   app/scripts/bundle.sh            release build into app/dist/
#   G95NC_SIGN_IDENTITY="..." ...    sign with a real identity instead of ad hoc (see app/README.md, Signing)
#   G95NC_INSTALL=1 ...              also put it in /Applications and open it
#   G95NC_RELEASE=1 ...              build the zip to publish: signed ad hoc whatever certificates this Mac has
#                                    (a personal one names its owner), checked for personal data
# Doesn't install or launch anything by default.

set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
APP="$HERE/dist/G95NC Switcher.app"
# Without G95NC_SIGN_IDENTITY, use the first stable code-signing identity in the keychain (Developer ID,
# Apple Development, or a self-made "G95NC Local"), so macOS keeps the Accessibility permission across
# rebuilds. Ad hoc ("-") only when there is none. G95NC_SIGN_IDENTITY=- forces ad hoc.
pick_identity() {
  local ids pat
  ids="$(security find-identity -v -p codesigning 2>/dev/null)"
  for pat in "Developer ID Application" "Apple Development" "G95NC Local"; do
    printf '%s\n' "$ids" | grep -F "\"$pat" | head -1 | awk '{print $2}' | grep . && return
  done
  echo -
}
if [ "${G95NC_RELEASE:-0}" = 1 ]; then
  IDENTITY="${G95NC_SIGN_IDENTITY:--}"
  case "$IDENTITY" in -|"Developer ID Application"*) ;; *) echo "A release is signed ad hoc or with a Developer ID, not \"$IDENTITY\"" >&2; exit 1 ;; esac
else
  IDENTITY="${G95NC_SIGN_IDENTITY:-$(pick_identity)}"
fi
VERSION="$(sed -n 's/^## \[\{0,1\}\([0-9][0-9.]*\).*/\1/p' "$ROOT/CHANGELOG.md" | head -n 1)"
VERSION="${VERSION:-0.0.0}"

cd "$HERE"
swift build -c release
BIN="$(swift build -c release --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/profiles"
cp "$BIN/G95NCSwitcher" "$APP/Contents/MacOS/G95NCSwitcher"
cp "$BIN/g9" "$APP/Contents/MacOS/g9"
if [ "${G95NC_RELEASE:-0}" = 1 ]; then strip -Sx "$APP/Contents/MacOS/G95NCSwitcher" "$APP/Contents/MacOS/g9"; fi
cp "$HERE"/profiles/*.json "$APP/Contents/Resources/profiles/"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
[ -f "$ROOT/mac/icon/AppIcon.icns" ] && cp "$ROOT/mac/icon/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.g95nc-switcher</string>
  <key>CFBundleName</key><string>G95NC Switcher</string>
  <key>CFBundleDisplayName</key><string>G95NC Switcher</string>
  <key>CFBundleExecutable</key><string>G95NCSwitcher</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>G95NC Switcher command</string>
      <key>CFBundleURLSchemes</key><array><string>g95nc</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

# Inner executables first, then the bundle. Ad hoc ("-") changes identity on every build, so macOS asks for
# Accessibility again each time; a stable identity keeps the permission (app/README.md, Signing).
codesign --force --options runtime --sign "$IDENTITY" "$APP/Contents/MacOS/g9"
codesign --force --options runtime --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"

# macOS registers a freshly built app's URL scheme on its own, and a g95nc:// link would then launch this
# build against the real monitor. Until the app replaces g95nc.sh, keep it unregistered unless asked.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ "${G95NC_REGISTER:-0}" = 1 ]; then
  "$LSREGISTER" -f "$APP" && echo "Registered the g95nc:// URL scheme"
else
  "$LSREGISTER" -u "$APP" 2>/dev/null || true
fi
if [ "$IDENTITY" = - ]; then SIGNED="ad hoc"; else SIGNED="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"; fi
echo "Built $APP (version $VERSION, signed: ${SIGNED%% (*})"

if [ "${G95NC_RELEASE:-0}" = 1 ]; then
  if grep -rqaF -e "$HOME" -e "/Users/$(id -un)" "$APP"; then
    echo "The app contains this Mac's home folder path; not zipping it" >&2; exit 1
  fi
  ZIP="$HERE/dist/G95NC-Switcher-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --norsrc --keepParent "$APP" "$ZIP"
  echo "Release zip: $ZIP"
  shasum -a 256 "$ZIP" | awk '{print "sha256: " $1}'
fi

# G95NC_INSTALL=1: quit the running app, put this build in /Applications (replacing the old copy) and open
# it there. The build in dist/ is unregistered so only the installed copy answers g95nc:// links.
if [ "${G95NC_INSTALL:-0}" = 1 ]; then
  DEST="/Applications/G95NC Switcher.app"
  pkill -f "G95NC Switcher.app/Contents/MacOS/G95NCSwitcher" 2>/dev/null && sleep 1
  rm -rf "$DEST"
  ditto "$APP" "$DEST"
  "$LSREGISTER" -u "$APP" 2>/dev/null || true
  "$LSREGISTER" -f "$DEST"
  open "$DEST"
  echo "Installed and opened $DEST"
fi
