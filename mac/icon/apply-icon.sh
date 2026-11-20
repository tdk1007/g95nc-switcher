#!/bin/bash
# Put AppIcon.icns on an osacompile applet (G9 Toggle.app). Run after every osacompile, since that
# rebuilds the app with the default script icon.
#   apply-icon.sh "$HOME/Applications/G9 Toggle.app"
# osacompile ships both applet.icns and an Assets.car with CFBundleIconName=applet; newer macOS shows
# the Assets.car one, so drop it and the plist key and let CFBundleIconFile=applet use our icns.
# Editing the bundle breaks osacompile's ad-hoc signature, so re-sign ad-hoc.
set -euo pipefail
APP="${1:?usage: apply-icon.sh /path/to/App.app}"
ICNS="$(cd "$(dirname "$0")" && pwd)/AppIcon.icns"
RES="$APP/Contents/Resources"

[ -f "$ICNS" ] || { echo "apply-icon: $ICNS missing" >&2; exit 1; }
[ -d "$RES" ] || { echo "apply-icon: $APP is not an app bundle" >&2; exit 1; }

cp "$ICNS" "$RES/applet.icns"
rm -f "$RES/Assets.car"
/usr/libexec/PlistBuddy -c "Delete :CFBundleIconName" "$APP/Contents/Info.plist" 2>/dev/null || true
codesign --force --sign - "$APP" >/dev/null 2>&1 || echo "apply-icon: re-signing failed (app still runs)" >&2
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true
