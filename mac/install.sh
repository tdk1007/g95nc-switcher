#!/bin/bash
# Set up the G95NC switcher on this Mac, using the scripts where this folder sits (move the folder somewhere
# permanent first, e.g. ~/Applications/g95nc-switcher; re-run after moving it). Safe to re-run.
#   1. BetterDisplay, betterdisplaycli and SwiftBar via Homebrew (skipped if already installed)
#   2. SwiftBar plugin symlink -> the menu bar icon (laptop = Work, desktop = Personal)
#   3. SwiftBar at login (LaunchAgent)
#   4. ~/Applications/G9 Toggle.app (one click / Spotlight)
# Then: g95nc.sh status should show the monitor. Only a direct HDMI cable from this Mac answers DDC; a dock
# usually blocks it.
#
#   install.sh              install
#   install.sh --dry-run    print what would be done, change nothing, don't talk to the monitor
#   install.sh --uninstall  remove the plugin link, the login item and G9 Toggle.app (keeps the apps,
#                           ~/.config/g95nc.conf and the log); combine with --dry-run to preview

set -eu

DRY=0; UNINSTALL=0
for a in "$@"; do
  case "$a" in
    --dry-run|-n) DRY=1 ;;
    --uninstall) UNINSTALL=1 ;;
    *) echo "usage: $(basename "$0") [--dry-run] [--uninstall]" >&2; exit 2 ;;
  esac
done

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/g95nc.sh"
PLUGIN="$HERE/swiftbar/g95nc.10m.sh"
APP="$HOME/Applications/G9 Toggle.app"
AGENT_LABEL="io.github.g95nc-switcher.swiftbar-login"
AGENT="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"

say() { printf '\n==> %s\n' "$*"; }
# Run a command, or only print it in dry-run mode.
run() {
  if [ "$DRY" = 1 ]; then printf '  would run:'; printf ' %q' "$@"; echo; else "$@"; fi
}

plugin_dir() {
  local d
  d="$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)"
  echo "${d:-$HOME/Library/Application Support/SwiftBar/Plugins}"
}

if [ "$UNINSTALL" = 1 ]; then
  say "Uninstall"
  link="$(plugin_dir)/g95nc.10m.sh"
  if [ -L "$link" ]; then run rm "$link"; else echo "No plugin link at $link"; fi
  if [ -f "$AGENT" ]; then run rm "$AGENT"; else echo "No login item at $AGENT"; fi
  if [ -d "$APP" ]; then run rm -rf "$APP"; else echo "No $APP"; fi
  [ "$DRY" = 1 ] || open -g "swiftbar://refreshallplugins" 2>/dev/null || true
  echo
  echo "Left in place: BetterDisplay, SwiftBar, betterdisplaycli, ~/.config/g95nc.conf, ~/Library/Logs/g95nc.log."
  echo "Remove the apps with: brew uninstall --cask betterdisplay swiftbar; brew uninstall betterdisplaycli"
  exit 0
fi

case "$HERE" in
  "$HOME/Downloads"*|/tmp/*|/private/*|/Volumes/*)
    echo "This folder is in a temporary place ($HERE)."
    echo "Move the whole folder somewhere permanent (e.g. ~/Applications) and run this again."
    exit 1 ;;
esac

[ "$DRY" = 1 ] && echo "Dry run: nothing will be changed."

run chmod +x "$SCRIPT" "$PLUGIN"
run xattr -dr com.apple.quarantine "$HERE" 2>/dev/null || true

say "Apps"
BREW="$(command -v brew || true)"
[ -z "$BREW" ] && [ -x /opt/homebrew/bin/brew ] && BREW=/opt/homebrew/bin/brew
need_app() { [ ! -d "/Applications/$1.app" ] && [ ! -d "$HOME/Applications/$1.app" ]; }
if [ -n "$BREW" ]; then
  if need_app BetterDisplay; then run "$BREW" install --cask betterdisplay; fi
  if need_app SwiftBar; then run "$BREW" install --cask swiftbar; fi
  command -v betterdisplaycli >/dev/null || [ -x /opt/homebrew/bin/betterdisplaycli ] \
    || [ -x /usr/local/bin/betterdisplaycli ] \
    || run "$BREW" install waydabber/betterdisplay/betterdisplaycli
else
  echo "Homebrew isn't installed. Install these by hand, then run this again:"
  echo "  BetterDisplay    https://github.com/waydabber/BetterDisplay/releases"
  echo "  betterdisplaycli https://github.com/waydabber/betterdisplaycli (copy it to /opt/homebrew/bin or /usr/local/bin)"
  echo "  SwiftBar         https://github.com/swiftbar/SwiftBar/releases"
  if need_app BetterDisplay || need_app SwiftBar; then exit 1; fi
fi
echo "BetterDisplay, SwiftBar and betterdisplaycli are in place."

say "Menu bar item (SwiftBar)"
PLUGDIR="$(plugin_dir)"
if [ -z "$(defaults read com.ameba.SwiftBar PluginDirectory 2>/dev/null || true)" ]; then
  run defaults write com.ameba.SwiftBar PluginDirectory -string "$PLUGDIR"
fi
run mkdir -p "$PLUGDIR"
run ln -sfn "$PLUGIN" "$PLUGDIR/g95nc.10m.sh"
echo "Plugin linked into $PLUGDIR"

say "SwiftBar at login"
# Skip if a login agent already starts SwiftBar (e.g. one made by an earlier version of this script).
if [ ! -f "$AGENT" ] && grep -lq "SwiftBar" "$HOME"/Library/LaunchAgents/*.plist 2>/dev/null; then
  echo "Already set up (another login agent starts SwiftBar)."
elif [ ! -f "$AGENT" ]; then
  run mkdir -p "$(dirname "$AGENT")"
  if [ "$DRY" = 1 ]; then
    echo "  would write: $AGENT (opens SwiftBar at login)"
  else
    cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AGENT_LABEL</string>
  <key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-g</string><string>-a</string><string>SwiftBar</string></array>
  <key>RunAtLoad</key><true/>
</dict>
</plist>
PLIST
    echo "Added $AGENT"
  fi
else
  echo "Already set up."
fi

say "G9 Toggle app"
run mkdir -p "$HOME/Applications"
if [ "$DRY" = 1 ]; then
  echo "  would build: $APP (runs $SCRIPT toggle)"
else
  TMP="$(mktemp -d)"
  # AppleScript string: escape backslashes and quotes in the path.
  esc="$(printf '%s' "$SCRIPT" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf 'do shell script quoted form of "%s" & " toggle"\n' "$esc" > "$TMP/toggle.applescript"
  rm -rf "$APP"
  osacompile -o "$APP" "$TMP/toggle.applescript"
  rm -rf "$TMP"
  # osacompile gives the default script icon; swap in ours (mac/icon/AppIcon.icns).
  "$HERE/icon/apply-icon.sh" "$APP" || echo "Couldn't set the app icon (the app still works)."
  echo "Built $APP"
fi

say "Display helper (parks the Mac's inputs, puts windows back)"
if [ "$DRY" = 1 ]; then
  echo "  would build: $HERE/bin/g95nc-displays from displays/g95nc-displays.swift (if missing)"
elif [ -x "$HERE/bin/g95nc-displays" ] || { mkdir -p "$HERE/bin" && /usr/bin/swiftc -O -o "$HERE/bin/g95nc-displays" "$HERE/displays/g95nc-displays.swift"; }; then
  echo "Ready: $HERE/bin/g95nc-displays"
else
  echo "Couldn't build it (xcode-select --install). Switching still works; parking is skipped."
fi
echo "Parking unplugs the Mac's inputs in software and needs BetterDisplay Pro. Without Pro, put"
echo "G95NC_PARK=mirror (or off) in ~/.config/g95nc.conf."
echo "To move windows back in Work, allow SwiftBar and G9 Toggle under System Settings > Privacy &"
echo "Security > Accessibility (macOS asks the first time you switch to Personal)."

say "Starting BetterDisplay and SwiftBar"
run open -g -a BetterDisplay
run open -g -a SwiftBar
if [ "$DRY" = 0 ]; then
  sleep 6
  open -g "swiftbar://refreshallplugins" 2>/dev/null || true
fi

say "Settings"
"$SCRIPT" config

say "Monitor check"
if [ "$DRY" = 1 ]; then
  echo "  would run: $SCRIPT status (reads from the monitor, changes nothing)"
  exit 0
fi
if "$SCRIPT" status; then
  echo
  echo "Done. Click the menu bar icon (laptop or desktop) for Toggle / Work / Personal."
else
  echo
  echo "Installed, but the monitor didn't answer. Check that this Mac has a direct HDMI cable to the G95NC,"
  echo "that BetterDisplay is running, then: $SCRIPT status"
fi
