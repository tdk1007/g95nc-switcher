#!/bin/bash
# <xbar.title>G95NC Switcher</xbar.title>
# <xbar.desc>One-click Work (Mac) / Personal (PC) input and split-screen switching for the Samsung Odyssey Neo G9 57" (G95NC).</xbar.desc>
# <swiftbar.hideRunInTerminal>true</swiftbar.hideRunInTerminal>
# <swiftbar.hideLastUpdated>true</swiftbar.hideLastUpdated>
# <swiftbar.hideDisablePlugin>true</swiftbar.hideDisablePlugin>
# <swiftbar.hideSwiftBar>true</swiftbar.hideSwiftBar>
#
# SwiftBar plugin; refreshes every 10 minutes (the .10m. in the name) and after every click.
# Symlink into your SwiftBar plugin folder (mac/install.sh does this). It finds g95nc.sh one folder up
# from its own real location; set G95NC_SCRIPT to override.
# The menu bar shows only an icon: laptop = Work (Mac split), desktop = Personal (PC), split rectangle =
# PC left + Mac right, warning = no reply.

self="$0"
while [ -L "$self" ]; do
  link="$(readlink "$self")"
  case "$link" in /*) self="$link" ;; *) self="$(dirname "$self")/$link" ;; esac
done
SCRIPT="${G95NC_SCRIPT:-$(cd "$(dirname "$self")/.." && pwd)/g95nc.sh}"

# Menu text (and the log path) follow ~/.config/g95nc.conf.
labels="$("$SCRIPT" labels 2>/dev/null)"
label() { printf '%s\n' "$labels" | sed -n "s/^$1=//p"; }
LOG="$(label log)"; LOG="${LOG:-$HOME/Library/Logs/g95nc.log}"

case "$("$SCRIPT" mode 2>/dev/null)" in
  work) echo "| sfimage=laptopcomputer" ;;
  personal) echo "| sfimage=desktopcomputer" ;;
  mixed) echo "| sfimage=rectangle.split.2x1" ;;
  *) echo "| sfimage=display.trianglebadge.exclamationmark" ;;
esac
echo "---"
echo "Toggle | bash='$SCRIPT' param1=toggle terminal=false refresh=true sfimage=arrow.left.arrow.right"
echo "Work — $(label work) | bash='$SCRIPT' param1=work terminal=false refresh=true sfimage=laptopcomputer"
echo "Personal — $(label personal) | bash='$SCRIPT' param1=personal terminal=false refresh=true sfimage=desktopcomputer"
echo "$(label mixed) | bash='$SCRIPT' param1=mixed terminal=false refresh=true sfimage=rectangle.split.2x1"
echo "---"
echo "Bring Mac windows back (unpark) | bash='$SCRIPT' param1=unpark terminal=false refresh=true sfimage=macbook.and.display"
echo "Status… | bash='$SCRIPT' param1=status terminal=true"
echo "Open log | bash=/usr/bin/open param1=-e param2='$LOG' terminal=false"
