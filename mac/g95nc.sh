#!/bin/bash
# Switch a Samsung Odyssey Neo G9 57" (G95NC) between modes over DDC/CI using BetterDisplay's CLI:
#   work      the Mac. Default (G95NC_WORK_MODE=pbp): PBP split, left = the dock, right = the direct cable.
#             G95NC_WORK_MODE=single: the direct cable full screen.
#   personal  split off, the PC full screen
#   mixed     PBP split, left = the PC, right = the Mac via the dock
#   toggle    work if the PC is full screen, personal otherwise (mixed counts as "otherwise")
# Other commands: park [mixed], unpark, status, mode, config, labels, diag (snapshot for the low-res dock
# screen), tag, get <vcp>, set <vcp> <value>
#
# Parking (G95NC_PARK, default disconnect): Personal soft-unplugs both Mac inputs (BetterDisplay Pro) so
# the Mac's windows and cursor move to the laptop screen; Mixed does the same for the direct cable. Work plugs them
# back in and restores the screen arrangement saved when the Mac was last on screen. unpark does that
# without touching the monitor.
#
# Which input is which is set in ~/.config/g95nc.conf or the environment (see "Settings" below). The
# defaults are: dock = HDMI 1, direct cable = HDMI 2, PC = DisplayPort.
#
# Verified on one G95NC from a Mac over a direct HDMI cable (a dock usually blocks DDC):
#   0x60 input   writes: 0x05 HDMI 1, 0x06 HDMI 2, 0x0F DisplayPort (firmware 1008.2).
#                reads on 1009.2: 0x11 HDMI 1, 0x12 HDMI 2, 0x0F DP. In PBP it reads the left pane's source.
#   0xE2 layout  writes: 0x00 off, 0x01 on with the last-used layout (PBP 2-way or PIP), 0x10 PIP.
#                From off, 0x03 (50/50) and 0x07 (3-way) are ignored, so 0x01 is the only way in.
#                Reads 0x39xx: 0x3900 single (last used PBP), 0x390E single (last used PIP), 0x3901 2-way PBP,
#                0x390F PIP. Needs firmware 1009.2 (1008.2 rejects it).
#   0xE3 panes   write (pane << 8) | source, pane 0 = left, 1 = right; source 0x00 HDMI 1, 0x01 HDMI 2,
#                0x02 HDMI 3, 0x10 DP. Reads (left source << 8) | right source.
#   PIP (E2=0x10, 3/4 + 1/4) only exits with E2=0x00, and once used, 0x01 brings PIP back instead of the
#   split until PBP is turned on once with the joystick. DDC can also go quiet for a minute after entering
#   it. Don't use it.
# Every layout change makes macOS drop and re-add the monitor, and BetterDisplay hands out new tagIDs.

set -u

CONF="${G95NC_CONFIG:-$HOME/.config/g95nc.conf}"
# shellcheck source=/dev/null
[ -f "$CONF" ] && . "$CONF"

# SwiftBar and G9 Toggle.app run with a minimal PATH, so look in both Homebrew locations too.
CLI="${BETTERDISPLAYCLI:-$(command -v betterdisplaycli 2>/dev/null \
  || { [ -x /usr/local/bin/betterdisplaycli ] && echo /usr/local/bin/betterdisplaycli; } \
  || echo /opt/homebrew/bin/betterdisplaycli)}"
TAG="${G95NC_TAG:-}"                         # BetterDisplay tagID; auto-detected when empty
CUR=""                                       # main input (0x60, decimal) read while finding the tag
FEATURE="${G95NC_FEATURE:-ddc}"              # ddc or ddcAlt; both worked for standard codes in testing
SETTLE="${G95NC_SETTLE:-4}"                  # seconds to wait after a pane write (monitor needs ~4 s)
LOG="${G95NC_LOG:-$HOME/Library/Logs/g95nc.log}"
NOTIFY="${G95NC_NOTIFY:-1}"                  # 0 = no macOS notifications

# Settings. Inputs are hdmi1, hdmi2, hdmi3 or dp.
#   G95NC_DIRECT   the Mac's direct cable, the one DDC goes over (a dock usually blocks it)
#   G95NC_DOCK     the Mac's second connection, e.g. through a dock; empty if there's only one cable
#   G95NC_PC       the other computer
# Work and Mixed are built from those. To place panes differently, set G95NC_WORK_LEFT / _RIGHT,
# G95NC_MIXED_LEFT / _RIGHT, G95NC_WORK_INPUT (single mode) or G95NC_PERSONAL_INPUT. Those also take raw
# values (an E3 write for panes, a 0x60 write for full screen), as older versions used.
DIRECT="${G95NC_DIRECT:-hdmi2}"
DOCK="${G95NC_DOCK-hdmi1}"
PC="${G95NC_PC:-dp}"
if [ -n "$DOCK" ]; then WORK_MODE="${G95NC_WORK_MODE:-pbp}"; else WORK_MODE="${G95NC_WORK_MODE:-single}"; fi
WORK_LAYOUT="${G95NC_WORK_LAYOUT:-0x01}"     # pbp mode: E2 write, "last-used layout" (PBP 2-way)
WORK_LEFT="${G95NC_WORK_LEFT:-${DOCK:-$DIRECT}}"
WORK_RIGHT="${G95NC_WORK_RIGHT:-$DIRECT}"
MIXED_LEFT="${G95NC_MIXED_LEFT:-$PC}"
MIXED_RIGHT="${G95NC_MIXED_RIGHT:-${DOCK:-$DIRECT}}"
WORK_INPUT="${G95NC_WORK_INPUT:-$DIRECT}"
PERSONAL_INPUT="${G95NC_PERSONAL_INPUT:-$PC}"

# Parking: while the monitor doesn't show a Mac input, take that input away from macOS so windows and the
# cursor stay on the laptop screen. disconnect = BetterDisplay Pro soft-unplug (DDC can't reach the
# monitor while unplugged, so every switch plugs back in first); mirror = the input mirrors the built-in
# screen (public macOS API, no Pro needed); off = leave the displays alone.
PARK="${G95NC_PARK:-disconnect}"
PARK_QUIET="${G95NC_PARK_QUIET:-1.5}"        # park once the displays have been still this long (max 6 s)

HERE="$(cd "$(dirname "$0")" && pwd)"
HELPER="${G95NC_HELPER:-$HERE/bin/g95nc-displays}"   # saves/restores the arrangement, mirror parking; "none" = never use it (tests)
HELPER_SRC="$HERE/displays/g95nc-displays.swift"
STATE_DIR="$HOME/Library/Application Support/G95NC"
PARKED="$STATE_DIR/parked"                   # line 1: method + mode, then one UUID per line
LOCK="$STATE_DIR/switch.lock"                # held by the running switch (directory with its pid)
SWITCHING="$STATE_DIR/switching"             # exists while Work still talks to the monitor (see start_restore)
RESTORE_PID=""                               # background screens-and-windows restore (see start_restore)
UNPARKED_COUNT=0                             # inputs the last unpark reconnected

VAL=""                                       # result of the last vcp_read
LAST_V=""; LAST_C=""                         # last accepted reply and its code, to spot stale echoes
LAYOUT=""; PANES=""                          # E2 and E3 as read by pbp_read (decimal, empty if unknown)

# Milliseconds in the timestamp, so the log shows where a switch spends its time.
log() {
  echo "$(/usr/bin/perl -MTime::HiRes=time -MPOSIX=strftime -e '$t=time; printf "%s.%03d", strftime("%Y-%m-%d %H:%M:%S", localtime $t), ($t-int $t)*1000') $*" \
    | tee -a "$LOG" >&2
}

notify() {
  [ "$NOTIFY" = 0 ] && return
  /usr/bin/osascript -e "display notification \"$1\" with title \"G95NC\"" >/dev/null 2>&1 || true
}

fail() { log "$1"; notify "$1"; exit 1; }

# One switch at a time. Two at once (a double click, Toggle while Work is still running) fight over the
# monitor and the park record; seen 2026-11-20, it left an input disconnected. A second switch is ignored
# with a notification. toggle execs work/personal under the same pid, which keeps the lock.
cleanup() {
  rm -f "$SWITCHING"
  [ -n "$RESTORE_PID" ] && wait "$RESTORE_PID" 2>/dev/null
  [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] && rm -rf "$LOCK"
}

take_lock() {
  local owner i
  mkdir -p "$STATE_DIR"
  for i in 1 2 3; do
    if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; G95NC_SWITCH_START=""; break; fi
    owner="$(cat "$LOCK/pid" 2>/dev/null)"
    [ "$owner" = "$$" ] && break                       # toggle exec'd us: same switch, keep its start time
    if [ -z "$owner" ]; then sleep 0.2; continue; fi   # just created; pid not written yet
    if kill -0 "$owner" 2>/dev/null; then
      log "busy: switch $owner is still running; ignoring '$1'"
      notify "Still switching, try again in a few seconds"
      exit 0
    fi
    rm -rf "$LOCK"                                     # left behind by a switch that was killed
  done
  [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ] || { rm -rf "$LOCK"; mkdir "$LOCK" && echo $$ > "$LOCK/pid"; }
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  [ -n "${G95NC_SWITCH_START:-}" ] || G95NC_SWITCH_START="$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')"
  export G95NC_SWITCH_START
  log "start $1 (pid $$)"
  wake_displays
}

# The Mac's screens asleep (idle, or the lock screen turned them off): DDC gets no reply and BetterDisplay's
# reconnect fails, so a switch started remotely (or by a script) would fail. Wake them, and keep them awake
# while this switch runs: the lock screen turns them off again after ~25 s whatever caffeinate says, so
# declare user activity every few seconds. Nothing happens when the screens are already on.
wake_displays() {
  local i
  build_helper || return 0
  "$HELPER" list 2>/dev/null | grep -q 'built-in.*inactive' || return 0
  log "the Mac's screens are asleep; waking them for this switch"
  ( while kill -0 $$ 2>/dev/null; do caffeinate -u -t 3 >/dev/null 2>&1; sleep 2; done ) &
  for i in $(seq 1 10); do
    sleep 0.5
    "$HELPER" list 2>/dev/null | grep -q 'built-in.*inactive' || return 0
  done
  log "screens still asleep after 5 s; trying anyway"
}

# Seconds since the switch started, for the "done" line.
elapsed() { /usr/bin/perl -MTime::HiRes=time -e 'printf "%.1f", time - $ARGV[0]' "${G95NC_SWITCH_START:-0}"; }

# 0x60 reports the same input under two codes (writes 0x05/0x06, reads 0x11/0x12 on 1009.2).
canon() {
  case "$1" in
    5|17) echo hdmi1 ;;
    6|18) echo hdmi2 ;;
    15) echo dp ;;
  esac
}

# Input name -> E3 source code (decimal): 0 HDMI 1, 1 HDMI 2, 2 HDMI 3, 16 DP.
source_code() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    hdmi1) echo 0 ;; hdmi2) echo 1 ;; hdmi3) echo 2 ;; dp|displayport) echo 16 ;;
  esac
}

source_input() {
  case "$1" in 0) echo hdmi1 ;; 1) echo hdmi2 ;; 2) echo hdmi3 ;; 16) echo dp ;; esac
}

source_name() {
  case "$1" in
    0) echo "HDMI 1" ;; 1) echo "HDMI 2" ;; 2) echo "HDMI 3" ;; 16) echo "DisplayPort" ;;
    *) printf '0x%02X\n' "$1" ;;
  esac
}

# What an input is for, from the settings: "dock", "direct" or "PC" (empty if none).
role() {
  case "$1" in
    "$(source_code "$DIRECT")") echo direct ;;
    "$(source_code "$DOCK")") echo dock ;;
    "$(source_code "$PC")") echo PC ;;
  esac
}

# Source name with its role, e.g. "HDMI 1 (dock)".
labeled() {
  local r
  r="$(role "$1")"
  echo "$(source_name "$1")${r:+ ($r)}"
}

input_name() {
  case "$(canon "$1")" in
    hdmi1|hdmi2|dp) labeled "$(source_code "$(canon "$1")")" ;;
    *) [ -z "$1" ] && echo "no reply" || printf 'unknown (0x%02X)\n' "$1" ;;
  esac
}

# A pane setting (input name or raw E3 write) -> E3 source code (decimal), empty if not valid.
pane_source() {
  local s
  s="$(source_code "$1")"
  [ -z "$s" ] && case "$1" in 0x[0-9a-fA-F]*|[0-9]*) s=$(( $1 & 0xFF )) ;; esac
  [ -n "$s" ] && valid_source "$s" && echo "$s"
}

# A full-screen setting (input name or raw 0x60 write) -> 0x60 write value, empty if unknown. The 0x60
# code for HDMI 3 hasn't been verified, so it needs a raw value.
input_code() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    hdmi1) echo 0x05 ;; hdmi2) echo 0x06 ;; dp|displayport) echo 0x0F ;;
    0x[0-9a-f]*|[0-9]*) echo "$1" ;;
  esac
}

# Check the settings and turn them into codes. Runs before any monitor command.
resolve() {
  local v
  for v in DIRECT PC; do
    [ -n "$(source_code "${!v}")" ] || fail "G95NC_$v=${!v} isn't an input (use hdmi1, hdmi2, hdmi3 or dp)"
  done
  [ -z "$DOCK" ] || [ -n "$(source_code "$DOCK")" ] \
    || fail "G95NC_DOCK=$DOCK isn't an input (use hdmi1, hdmi2, hdmi3, dp or leave it empty)"
  case "$WORK_MODE" in pbp|single) ;; *) fail "G95NC_WORK_MODE=$WORK_MODE: use pbp or single" ;; esac
  for v in WORK_LEFT WORK_RIGHT MIXED_LEFT MIXED_RIGHT; do
    [ -n "$(pane_source "${!v}")" ] || fail "G95NC_$v=${!v} isn't an input (use hdmi1, hdmi2, hdmi3 or dp)"
  done
  WORK_LEFT=$(( $(pane_source "$WORK_LEFT") )); WORK_RIGHT=$(( 0x100 | $(pane_source "$WORK_RIGHT") ))
  MIXED_LEFT=$(( $(pane_source "$MIXED_LEFT") )); MIXED_RIGHT=$(( 0x100 | $(pane_source "$MIXED_RIGHT") ))
  WORK_LEFT="$(printf '0x%04X' "$WORK_LEFT")"; WORK_RIGHT="$(printf '0x%04X' "$WORK_RIGHT")"
  MIXED_LEFT="$(printf '0x%04X' "$MIXED_LEFT")"; MIXED_RIGHT="$(printf '0x%04X' "$MIXED_RIGHT")"
  # Full screen on an input with no known 0x60 code fails only when that mode is used (need_input).
  WORK_INPUT_SET="$WORK_INPUT"; PERSONAL_INPUT_SET="$PERSONAL_INPUT"
  WORK_INPUT="$(input_code "$WORK_INPUT")"; PERSONAL_INPUT="$(input_code "$PERSONAL_INPUT")"
}

need_input() {
  [ -n "${!1}" ] || fail "G95NC_$1=$2: the full-screen code for that input isn't known; set a raw 0x60 value"
}

# Menu and notification text for each mode, from the settings.
pane_name() { source_name $(( $1 & 0xFF )); }
work_label() {
  if [ "$WORK_MODE" = pbp ]; then echo "$(pane_name "$WORK_LEFT") | $(pane_name "$WORK_RIGHT")"
  elif [ -n "$WORK_INPUT" ]; then input_name $(( WORK_INPUT ))
  else echo "$WORK_INPUT_SET"; fi
}
personal_label() {
  local c=""
  [ -n "$PERSONAL_INPUT" ] && c="$(canon $(( PERSONAL_INPUT )))"
  if [ -n "$c" ]; then source_name "$(source_code "$c")"
  elif [ -n "$(source_code "$PERSONAL_INPUT_SET")" ]; then source_name "$(source_code "$PERSONAL_INPUT_SET")"
  else echo "$PERSONAL_INPUT_SET"; fi
}
mixed_label() {
  local l=$(( MIXED_LEFT & 0xFF )) r=$(( MIXED_RIGHT & 0xFF ))
  if [ "$(role "$l")" = PC ] && [ -n "$(role "$r")" ] && [ "$(role "$r")" != PC ]; then
    echo "PC left, Mac ($(source_name "$r")) right"
  else
    echo "$(labeled "$l") left, $(labeled "$r") right"
  fi
}

require_cli() {
  [ -x "$CLI" ] || fail "betterdisplaycli not found. Install: brew install waydabber/betterdisplay/betterdisplaycli"
  # The CLI only talks to a running BetterDisplay.app.
  if ! pgrep -xq BetterDisplay; then
    log "starting BetterDisplay"
    open -g -a BetterDisplay
    sleep 5
  fi
}

# Digits of the last line of a betterdisplaycli read; empty on failure ("Failed.").
parse_value() {
  local line
  line="$(printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | tail -n 1)"
  if printf '%s' "$line" | grep -qiE 'fail|error|timed out'; then return; fi
  if printf '%s' "$line" | grep -qE '0x[0-9a-fA-F]+'; then
    printf '%d' "$(printf '%s' "$line" | grep -oE '0x[0-9a-fA-F]+' | tail -n 1)"
  else
    printf '%s' "$line" | grep -oE '[0-9]+' | tail -n 1
  fi
}

raw_get() {
  "$CLI" get --tagID="$1" --feature="$FEATURE" --vcp="$2" 2>&1
}

# Each code has its own value range, so a stale echo of another code's reply fails these checks.
valid_input() { [ -n "$(canon "$1")" ]; }
valid_layout() { [ $(( $1 >> 8 )) -eq $(( 0x39 )) ]; }
valid_source() { case "$1" in 0|1|2|16) return 0 ;; esac; return 1; }
valid_panes() { valid_source $(( $1 >> 8 )) && valid_source $(( $1 & 0xFF )); }

# Read a code into VAL (decimal; empty if no believable reply). betterdisplaycli sometimes returns the
# previous reply instead of failing, even seconds later, so a reply that repeats a different code's answer
# or fails the code's range check ($2) is retried.
# $3: tries (default 4, 1 s apart). A read takes ~30 ms.
vcp_read() {
  local vcp="$1" check="${2:-}" tries="${3:-4}" v i
  VAL=""
  for i in $(seq 1 "$tries"); do
    v="$(parse_value "$(raw_get "$TAG" "$vcp")")"
    if [ -n "$v" ] && ! { [ "$v" = "$LAST_V" ] && [ "$vcp" != "$LAST_C" ]; } \
       && { [ -z "$check" ] || "$check" "$v"; }; then
      VAL="$v"; LAST_V="$v"; LAST_C="$vcp"
      return 0
    fi
    [ "$i" -lt "$tries" ] && sleep 1
  done
  return 1
}

# One line per G95NC connection (the monitor shows up once per connected HDMI cable; only the direct cable
# answers DDC, the dock blocks it). The identifiers come back as pretty-printed JSON objects separated by "},{".
g95nc_entries() {
  "$CLI" get --identifiers 2>/dev/null | tr -d '\n' | sed 's/},{/}\
{/g' | grep -i 'G95NC'
}

# Field ($1: tagID, UUID or displayID) of each G95NC entry, or of the entry with tagID $2.
g95nc_field() {
  local entries; entries="$(g95nc_entries)"
  [ -n "${2:-}" ] && entries="$(printf '%s\n' "$entries" | grep -E "\"tagID\" *: *\"$2\"")"
  printf '%s\n' "$entries" | grep -oE "\"$1\" *: *\"[^\"]+\"" | sed -E 's/.*: *"([^"]+)"/\1/'
}

g95nc_tags() { g95nc_field tagID; }

# The tags on one line, to compare before and after a layout change.
tag_list() { g95nc_tags | paste -sd ' ' -; }

# Set TAG to the G95NC connection that answers DDC, and CUR to its input reading. Returns 1 if none does.
# $1: reads per connection (default 4, 1 s apart; the polling loops pass 1 and poll every 0.5 s instead,
# so the dock's connection, which never answers, doesn't cost 4 s per round).
try_find_tag() {
  local t
  for t in $(g95nc_tags); do
    TAG="$t"
    if vcp_read 0x60 valid_input "${1:-4}"; then CUR="$VAL"; return 0; fi
  done
  TAG=""
  return 1
}

# Poll for a connection that answers DDC: one read per connection every 0.5 s for up to $1 seconds, then
# one last full try.
poll_tag() {
  local i
  for i in $(seq 1 $(( $1 * 2 ))); do
    try_find_tag 1 && return 0
    sleep 0.5
  done
  try_find_tag
}

find_tag() {
  [ -n "$TAG" ] && return
  if [ -n "${JUST_UNPARKED:-}" ]; then
    # Right after unparking, the inputs take a few seconds to come back.
    poll_tag 20 && return
  else
    try_find_tag && return
  fi
  fail "No G95NC connection answers DDC (tags: $(tag_list)). Is the direct $(source_name "$(source_code "$DIRECT")") cable plugged in?"
}

# --- Parking the Mac's inputs (see PARK above) ---

# Run the display helper, building it first if it's missing or older than its source. Output goes to the log.
build_helper() {
  [ "$HELPER" = none ] && return 1
  [ -x "$HELPER" ] && ! [ "$HELPER_SRC" -nt "$HELPER" ] && return 0
  mkdir -p "$(dirname "$HELPER")"
  /usr/bin/swiftc -O -o "$HELPER" "$HELPER_SRC" >>"$LOG" 2>&1 && return 0
  log "couldn't build $HELPER (needs Xcode command line tools: xcode-select --install)"; return 1
}

helper() {
  local out rc
  build_helper || return 1
  out="$("$HELPER" "$@" 2>&1)"; rc=$?
  [ -n "$out" ] && log "displays $1: $(printf "%s" "$out" | tr "\n" " ")"
  return $rc
}

# Mode the inputs were parked for (personal or mixed); empty if nothing is parked.
parked_mode() { [ -s "$PARKED" ] && head -n 1 "$PARKED" | awk '{print $2}'; }

# Remember where the monitor's screens sit while the Mac is on screen, so Work can put them back.
save_arrangement() {
  [ "$PARK" = off ] && return 0
  case "$(canon "$CUR")" in
    hdmi1|hdmi2)
      helper save
      if ! helper windows-save; then
        # No Accessibility permission for whatever app ran this (SwiftBar, G9 Toggle, Terminal): ask once.
        "$HELPER" trusted --prompt >/dev/null 2>&1
        notify "To put windows back in Work, allow this app under Privacy & Security > Accessibility"
      fi
      ;;
  esac
  return 0
}

# Work: screens back where they were, then the windows that were on them, as soon as the saved screens are
# back. Runs `g95nc-displays restore` in the background from right after unpark, so windows go back while
# the script is still waiting on the monitor; it keeps putting back windows macOS moves (it sometimes does
# a few seconds after the screens come back) until finish_restore says the switch is done and things have
# been still for 3 s. Its lines go to the log as they happen.
start_restore() {
  [ "$PARK" = off ] && return 0
  build_helper || return 0
  : > "$SWITCHING"
  ( "$HELPER" restore --marker "$SWITCHING" 2>&1 | while IFS= read -r l; do log "displays restore: $l"; done ) &
  RESTORE_PID=$!
}

finish_restore() {
  rm -f "$SWITCHING"
  [ -n "$RESTORE_PID" ] && wait "$RESTORE_PID" 2>/dev/null
  RESTORE_PID=""
  return 0
}

# After Work or unpark: are as many monitor screens online as we expect ($1)? If not, an input didn't come
# back. Seen 2026-11-20: HDMI 1 (dock) went "Non-PnP" while unplugged, and neither reconnect by UUID,
# connectAllDisplays nor reinitialize brought it back; only replugging the dock did.
check_inputs() {
  local want="$1" have
  build_helper || return 0
  have="$("$HELPER" externals 2>/dev/null | grep -c .)"
  [ "$have" -ge "$want" ] && return 0
  log "only $have of $want monitor inputs are back (BetterDisplay: $(tag_list)); replug the dock"
  notify "Only $have of $want monitor inputs came back. Unplug and replug the dock (HDMI 1), then try again."
}

# The dock (Dell WD19TB, HDMI 1) sometimes hands macOS no EDID after a switch: the screen comes back at a
# low generic resolution (BetterDisplay: "Non-PnP", 1024x768), and reinitialize/replug fix it only
# sometimes. After every switch that shows a Mac input, log one line about the screens; if one is LOW,
# save a full snapshot to $DIAG_DIR and notify, so the bad state can be compared with good ones.
DIAG_DIR="$HOME/Library/Logs/g95nc-diag"

diag_snapshot() {
  local f t; f="$DIAG_DIR/$(date '+%Y-%m-%d_%H%M%S')-$1.txt"
  mkdir -p "$DIAG_DIR"
  {
    echo "# g95nc snapshot ($1) $(date '+%Y-%m-%d %H:%M:%S')"
    echo; echo "## Screens (external: uuid, size, EDID vendor/model; Samsung = 19501)"; "$HELPER" list; "$HELPER" screens
    echo; echo "## BetterDisplay identifiers"; "$CLI" get --identifiers 2>&1
    echo; echo "## BetterDisplay connected/resolution per display"
    for t in $("$CLI" get --identifiers 2>/dev/null | grep -oE '"tagID" *: *"[0-9]+"' | grep -oE '[0-9]+'); do
      echo "tag $t: connected=$("$CLI" get --tagID="$t" --connected 2>&1 | tail -1)" \
        "resolution=$("$CLI" get --tagID="$t" --resolution 2>&1 | tail -1)" \
        "connectionMode=$("$CLI" get --tagID="$t" --connectionMode 2>&1 | tail -1)"
    done
    echo; echo "## Monitor over the direct cable (read-only)"
    if [ -n "$TAG" ]; then
      for v in 0x60 0xE2 0xE3; do echo "$v=$(raw_get "$TAG" "$v" | tail -1)"; sleep 0.3; done
    else echo "(no DDC tag)"; fi
    echo; echo "## system_profiler displays"; system_profiler SPDisplaysDataType 2>/dev/null
    echo; echo "## EDID as macOS saw it (AppleCLCD2)"
    ioreg -lw0 -r -c AppleCLCD2 2>/dev/null | grep -E '"(EDID UUID|ProductName|DisplayAttributes)"' | cut -c1-400
    echo; echo "## Dock (Thunderbolt)"; system_profiler SPThunderboltDataType 2>/dev/null | sed -n '/WD19TB/,/^$/p'
    echo; echo "## Last 60 log lines"; tail -n 60 "$LOG"
  } > "$f" 2>&1
  log "snapshot saved: $f"
  echo "$f"
}

check_dock() {
  local scr rc
  build_helper || return 0
  scr="$("$HELPER" screens 2>/dev/null)"; rc=$?
  log "screens: $(echo "$scr" | awk '{print substr($1,1,8), $2, $4, $NF}' | paste -sd ';' -)"
  if [ $rc -eq 4 ] || "$CLI" get --identifiers 2>/dev/null | grep -qi 'Non-PnP'; then
    log "dock screen came back without the monitor's EDID (low resolution)"
    diag_snapshot "$1" >/dev/null
    notify "Dock screen came back at low resolution. Snapshot saved to ~/Library/Logs/g95nc-diag."
  fi
}

# Wait until macOS has finished adding/removing the monitor's screens: no display change for $1 s (at most
# $2 s). Falls back to a plain sleep without the helper.
settle_displays() {
  if build_helper; then helper quiet "$1" "$2"; else sleep "$2"; fi
}

# park <mode> <uuid>...: take these G95NC inputs away from macOS.
park() {
  local mode="$1" u ids="" failed="" done_list=""
  shift
  [ "$PARK" = off ] || [ $# -eq 0 ] && return 0
  if build_helper && ! "$HELPER" list 2>/dev/null | grep -q built-in; then
    log "no built-in screen (lid closed?), not parking"; return 0
  fi
  # Let macOS finish re-adding the monitor after the switch, so every input is there to be parked.
  settle_displays "$PARK_QUIET" 6
  mkdir -p "$(dirname "$PARKED")"
  local ext_before=""
  build_helper && ext_before="$("$HELPER" externals 2>/dev/null)"
  if [ "$PARK" = mirror ]; then
    for u in "$@"; do
      ids="$ids $(g95nc_entries | grep -E "\"UUID\" *: *\"$u\"" | grep -oE '"displayID" *: *"[0-9]+"' | grep -oE '[0-9]+')"
    done
    # shellcheck disable=SC2086  # one display id per word
    helper park $ids || { notify "Couldn't park the Mac's monitor inputs (see log)"; return 0; }
    done_list="$*"
  else
    for u in "$@"; do
      if "$CLI" set --UUID="$u" --connected=off >/dev/null 2>&1; then done_list="$done_list $u"
      else failed="$failed $u"; fi
    done
    if [ -n "$failed" ]; then
      sleep 3
      for u in $failed; do
        # shellcheck disable=SC2015  # the log only runs if the disconnect failed
        "$CLI" set --UUID="$u" --connected=off >/dev/null 2>&1 && done_list="$done_list $u" \
          || log "couldn't disconnect $u"
      done
    fi
  fi
  [ -z "$done_list" ] && return 0
  if [ "$PARK" = disconnect ] && [ "$mode" = personal ]; then
    # An input macOS re-adds right after parking would sit there unparked, collecting windows nobody can
    # see. Look once more after things settle and park any G95NC entry that showed up.
    # Not a nameless screen: parking HDMI 2 can bring HDMI 1 back as "Non-PnP" 1024x768 (UUID 4575...,
    # seen twice 2026-11-20), and once that input was disconnected it only came back with a physical dock
    # replug. Leave it alone (Work's restore brings windows back from it); just log it.
    settle_displays 1.5 5
    local ext_new=""
    [ -n "$ext_before" ] && ext_new="$("$HELPER" externals 2>/dev/null | grep -vxF "$ext_before")"
    for u in $ext_new; do
      g95nc_field UUID | grep -qxF "$u" || log "screen $u appeared after parking (not a G95NC entry); left connected"
    done
    for u in $(g95nc_field UUID); do
      case " $done_list " in *" $u "*) continue ;; esac
      if "$CLI" set --UUID="$u" --connected=off >/dev/null 2>&1; then done_list="$done_list $u"; log "parked late input $u"
      else log "couldn't park late input $u"; fi
    done
  fi
  # shellcheck disable=SC2086  # one UUID per word
  { echo "$PARK $mode"; printf '%s\n' $done_list; } > "$PARKED"
  # shellcheck disable=SC2086  # one UUID per word
  log "parked for $mode ($PARK):$(printf " %s" $done_list)"
}

# Give every parked input back to macOS. Sets JUST_UNPARKED so find_tag waits for the monitor to answer.
unpark() {
  local method u still="" i state
  [ -s "$PARKED" ] || return 0
  method="$(head -n 1 "$PARKED" | awk '{print $1}')"
  if [ "$method" = mirror ]; then
    helper park
  else
    for u in $(tail -n +2 "$PARKED"); do "$CLI" set --UUID="$u" --connected=on >/dev/null 2>&1; done
    # Check they're really back before forgetting them: with the Mac's screens asleep the reconnect can
    # fail without an error (2026-11-20), and a lost park record leaves the inputs unplugged for good.
    # "off" = still unplugged; anything else (on, or an identity BetterDisplay no longer knows) counts as done.
    for i in 1 2 3 4 5 6; do
      still=""
      for u in $(tail -n +2 "$PARKED"); do
        state="$("$CLI" get --UUID="$u" --connected 2>/dev/null | tail -n 1)"
        [ "$state" = off ] && still="$still $u"
      done
      [ -z "$still" ] && break
      [ "$i" = 3 ] && { log "inputs still unplugged:$still; reconnecting all displays"; "$CLI" perform --connectAllDisplays >/dev/null 2>&1; }
      sleep 0.5
    done
    if [ -n "$still" ]; then
      # shellcheck disable=SC2086  # one UUID per word
      { head -n 1 "$PARKED"; printf '%s\n' $still; } > "$PARKED.tmp" && mv "$PARKED.tmp" "$PARKED"
      fail "Couldn't plug the Mac's monitor inputs back in (were the screens asleep?). Try again, or BetterDisplay > Connect all displays."
    fi
  fi
  UNPARKED_COUNT=$(( $(wc -l < "$PARKED") - 1 ))
  rm -f "$PARKED"
  log "unparked ($method)"
  JUST_UNPARKED=1   # find_tag polls until the direct cable answers again (used to be a fixed sleep 3 first)
}

# After a layout change macOS drops and re-adds the monitor (one or both inputs, ~4-12 s later), and
# BetterDisplay may or may not hand out new tagIDs. With the helper: wait until macOS has re-added the
# screens and they've been still for 1 s ($2 = snapshot from before the write), then poll every 0.5 s for
# the connection that answers. Without it: wait for the tag list ($1) to change, as before.
# $3: seconds to wait for the drop to start (once it has, it always waits for the screens to come back).
# Measured 2026-11-20: split off drops a screen ~1.5 s after the write or not at all; split on ~9 s after.
retag() {
  local before="$1" snap="${2:-}" wait="${3:-15}" out i
  if [ -n "$snap" ]; then
    out="$("$HELPER" wait-change "$snap" "$wait" 1 "${4:-45}" 2>&1)"
    log "displays: ${out:-wait-change failed}"
  else
    for i in $(seq 1 80); do
      sleep 0.5
      [ "$(tag_list)" != "$before" ] && break
    done
  fi
  TAG=""; LAST_V=""; LAST_C=""
  poll_tag 20 && { log "monitor back (tag $TAG)"; return 0; }
  fail "Monitor didn't come back after the layout change (see $LOG)"
}

vcp_set() {
  local out
  out="$("$CLI" set --tagID="$TAG" --feature="$FEATURE" --vcp="$1" --value="$2" 2>&1)"
  log "set $1=$2 ${out:+-> $out}"
}

# Layout (E2) and pane sources (E3). Firmware 1008.2 doesn't answer these; both stay empty then.
pbp_read() {
  LAYOUT=""; PANES=""
  vcp_read 0xE2 valid_layout && LAYOUT="$VAL"
  vcp_read 0xE3 valid_panes && PANES="$VAL"
  return 0
}

# PBP 2-way or 3-way (0x3901-0x3909). Single, PIP and the 0x390E seen after a joystick PIP exit are not.
is_split() { [ -n "$LAYOUT" ] && [ $(( LAYOUT & 0xFF )) -ge 1 ] && [ $(( LAYOUT & 0xFF )) -le 9 ]; }

layout_set() {
  local before snap=""
  before="$(tag_list)"
  build_helper && snap="$("$HELPER" snapshot 2>/dev/null)"
  vcp_set 0xE2 "$1"
  # Split off: drop within 6 s, back within 10 s or only after Personal parks HDMI 2 (park() catches that).
  if [ $(( $1 )) -eq 0 ]; then retag "$before" "$snap" 6 10; else retag "$before" "$snap" 15 45; fi
}

# Before a retry: if the connection we were talking to is gone (macOS re-added the input under a new
# tagID after all), find the one that answers now.
ensure_tag() {
  case " $(tag_list) " in *" $TAG "*) return 0 ;; esac
  log "tag $TAG is gone; looking for the monitor again"
  TAG=""; LAST_V=""; LAST_C=""
  poll_tag 20 && { log "monitor back (tag $TAG)"; return 0; }
  fail "Monitor didn't come back (see $LOG)"
}

# Write the main input, then poll until the monitor reports it (it re-syncs for a few seconds after each
# switch and answers late or not at all meanwhile). One rewrite if it never shows up.
set_input() {
  local want got try _
  want="$(canon $(( $1 )))"
  if [ "$(canon "$CUR")" = "$want" ]; then log "already on $(input_name "$CUR")"; return 0; fi
  for try in 1 2; do
    [ "$try" -gt 1 ] && ensure_tag
    vcp_set 0x60 "$1"
    for i in $(seq 1 24); do
      sleep 0.5
      got=""; vcp_read 0x60 valid_input 1 && got="$VAL"
      [ "$(canon "$got")" = "$want" ] && { log "input reads $(input_name "$got")"; return 0; }
    done
    log "input still reads ${got:-none}, wanted $1 (try $try)"
  done
  return 1
}

# Split on if needed, then set whichever pane isn't on its source yet ($1/$2 are E3 writes for the left
# and right pane). E3 reads back (left source << 8) | right source, so the end state can be checked like the
# input is in single mode. $3 names the command for messages.
split_panes() {
  local left="$1" right="$2" what="$3" want try first
  want=$(( ((left & 0xFF) << 8) | (right & 0xFF) ))
  pbp_read
  [ -n "$LAYOUT" ] || fail "$what: the monitor doesn't answer PBP reads (firmware 1009.2 needed; see log)"
  if ! is_split; then
    layout_set "$WORK_LAYOUT"
    pbp_read
    if [ "$LAYOUT" = $(( 0x390F )) ]; then
      # 0x01 restores the last-used layout. If that was PIP, no DDC code gets from there (or from off) to
      # 2-way PBP on 1009.2 (0x03 and 0x07 are ignored), so back out and ask for the joystick once.
      layout_set 0x00
      fail "Monitor remembered PIP. Turn on PBP (side by side) once with the joystick, then retry $what."
    fi
    is_split || fail "$what: PBP didn't turn on (layout reads ${LAYOUT:-none})"
  fi
  for try in 1 2; do
    [ "$PANES" = "$want" ] && return 0
    [ "$try" -gt 1 ] && ensure_tag
    # Moving a source to the other pane while it's still showing there may be refused, so when the new
    # left source is what the right pane shows now, set the right pane first.
    first=left
    [ -n "$PANES" ] && [ $(( PANES & 0xFF )) -eq $(( left & 0xFF )) ] && first=right
    local writes=""
    if [ "$first" = right ]; then
      writes="$right $left"
    else
      if [ -z "$PANES" ] || [ $(( PANES >> 8 )) -ne $(( left & 0xFF )) ]; then writes="$left"; fi
      if [ -z "$PANES" ] || [ $(( PANES & 0xFF )) -ne $(( right & 0xFF )) ]; then writes="$writes $right"; fi
    fi
    # SETTLE between writes (the monitor ignores a pane write that comes sooner), but after the last one
    # only until E3 reads back what we want: that's the end state, and no further write follows.
    local w n=0 i
    for w in $writes; do
      [ $n -gt 0 ] && sleep "$SETTLE"
      vcp_set 0xE3 "$w"; n=$(( n + 1 ))
    done
    PANES=""
    for i in $(seq 1 $(( SETTLE * 2 ))); do
      sleep 0.5
      vcp_read 0xE3 valid_panes 1 && [ "$VAL" = "$want" ] && { PANES="$VAL"; log "panes read back"; break; }
    done
    [ "$PANES" = "$want" ] || pbp_read
  done
  [ "$PANES" = "$want" ] || fail "$what: panes read ${PANES:-none}, wanted $want (see $LOG)"
}

# work, personal, mixed or unknown. Personal = the PC full screen; mixed = split with the PC on the left
# (0x60 reads the left pane); anything else showing the Mac counts as work.
current_mode() {
  if [ -z "$CUR" ]; then echo unknown; return; fi
  if [ "$(canon "$CUR")" != "$(canon $(( ${PERSONAL_INPUT:-0} )))" ]; then echo work; return; fi
  vcp_read 0xE2 valid_layout && LAYOUT="$VAL"
  if is_split; then echo mixed; else echo personal; fi
}

# Every switch first gives parked inputs back to macOS (DDC needs the direct cable connected), then switches
# the monitor, then parks whatever the new mode doesn't show: Personal parks both Mac inputs, Mixed parks
# HDMI 2, Work parks nothing and puts the screens back where save_arrangement found them.
case "${1:-}" in
  toggle|work|mixed|personal|status|mode|config|labels) resolve ;;
esac

case "${1:-}" in
  toggle)
    take_lock toggle; require_cli
    case "$(parked_mode)" in
      personal) exec "$0" work ;;
      mixed) exec "$0" personal ;;
    esac
    find_tag
    if [ "$(current_mode)" = personal ]; then exec "$0" work; else exec "$0" personal; fi
    ;;
  work)
    take_lock work; require_cli; unpark
    start_restore   # windows go back as soon as the saved screens are, while we talk to the monitor
    find_tag
    if [ "$WORK_MODE" = pbp ]; then
      log "-> WORK (pbp): layout $WORK_LAYOUT, left $WORK_LEFT, right $WORK_RIGHT"
      split_panes "$WORK_LEFT" "$WORK_RIGHT" Work
      # The direct cable's pane (HDMI 2 here) sometimes stays black after Work although every DDC read and macOS's
      # video mode look right (2 of 5 runs on 2026-11-20); BetterDisplay's reinitialize makes the link
      # renegotiate and fixed it both times. It can't be detected, so always do it (the pane blinks once).
      "$CLI" perform --tagID="$TAG" --reinitialize >/dev/null 2>&1 && log "reinitialized the direct cable's connection (tag $TAG)"
      settle_displays 1 4
    else
      need_input WORK_INPUT "$WORK_INPUT_SET"
      log "-> WORK: input $WORK_INPUT"
      pbp_read
      is_split && layout_set 0x00
      set_input "$WORK_INPUT" || fail "Work: monitor didn't switch (see $LOG)"
    fi
    log "monitor done ($(elapsed)s); waiting for windows to settle"
    finish_restore
    [ "$WORK_MODE" = pbp ] && check_inputs 2
    check_dock work
    log "done work ($(elapsed)s)"
    notify "Work mode ($(work_label))"
    ;;
  mixed)
    take_lock mixed; require_cli; unpark; find_tag
    save_arrangement
    log "-> MIXED: left $MIXED_LEFT, right $MIXED_RIGHT"
    split_panes "$MIXED_LEFT" "$MIXED_RIGHT" Mixed
    # The direct cable (the one that answers DDC) isn't on screen in this layout.
    # shellcheck disable=SC2046  # one UUID per word
    park mixed $(g95nc_field UUID "$TAG")
    check_dock mixed
    log "done mixed ($(elapsed)s)"
    notify "$(mixed_label)"
    ;;
  personal)
    take_lock personal; require_cli
    if [ "$(parked_mode)" = personal ]; then log "already Personal (Mac inputs parked)"; exit 0; fi
    unpark; find_tag
    need_input PERSONAL_INPUT "$PERSONAL_INPUT_SET"
    save_arrangement
    log "-> PERSONAL: input $PERSONAL_INPUT"
    pbp_read
    is_split && layout_set 0x00
    set_input "$PERSONAL_INPUT" || fail "Personal: monitor didn't switch (see $LOG)"
    # shellcheck disable=SC2046  # one UUID per word
    park personal $(g95nc_field UUID)
    log "done personal ($(elapsed)s)"
    notify "Personal mode ($(personal_label))"
    ;;
  park)
    # Park the Mac's inputs now without touching the monitor (personal = both, mixed = the direct cable only).
    take_lock park; require_cli; find_tag
    # shellcheck disable=SC2046  # one UUID per word
    if [ "${2:-personal}" = mixed ]; then park mixed $(g95nc_field UUID "$TAG")
    else park personal $(g95nc_field UUID); fi
    ;;
  unpark)
    # Give the Mac's inputs back without touching the monitor.
    take_lock unpark; require_cli; unpark
    start_restore; finish_restore
    [ "${UNPARKED_COUNT:-0}" -gt 0 ] && check_inputs "$UNPARKED_COUNT"
    check_dock unpark
    ;;
  status)
    require_cli
    if [ -s "$PARKED" ]; then
      echo "parked: $(head -n 1 "$PARKED") — $(( $(wc -l < "$PARKED") - 1 )) Mac input(s) handed back on the next switch"
      if ! try_find_tag; then echo "mode:   $(parked_mode) (from the park record; DDC is off while parked)"; exit 0; fi
    fi
    find_tag
    pbp_read
    echo "tagID:  $TAG"
    echo "input:  $(input_name "$CUR")"
    if [ -z "$LAYOUT" ]; then echo "layout: no reply"
    elif is_split; then printf 'layout: PBP (0x%04X)\n' "$LAYOUT"
    else printf 'layout: single (0x%04X)\n' "$LAYOUT"; fi
    [ -n "$PANES" ] && is_split && \
      echo "panes:  left $(source_name $(( PANES >> 8 ))), right $(source_name $(( PANES & 0xFF )))"
    echo "mode:   $(current_mode)"
    echo "work:   $WORK_MODE"
    echo "park:   $PARK"
    ;;
  mode)
    # One word for the menu bar: work, personal, mixed or unknown. While parked, the park record answers
    # (a disconnected input can't be asked).
    if [ -s "$PARKED" ]; then parked_mode; exit 0; fi
    require_cli; try_find_tag
    current_mode
    ;;
  diag)
    # Snapshot the screens, BetterDisplay, the monitor and the dock now (read-only); prints the file.
    require_cli; build_helper || exit 1
    try_find_tag 1 || TAG=""
    diag_snapshot manual
    ;;
  labels)
    # Menu text for the SwiftBar plugin, one "mode=text" line each. Doesn't talk to the monitor.
    if [ "$WORK_MODE" = pbp ]; then echo "work=Mac split ($(work_label | sed 's/ | / + /'))"
    else echo "work=Mac ($(source_name "$(source_code "$(canon $(( ${WORK_INPUT:-0} )))")"))"; fi
    echo "personal=PC ($(personal_label))"
    echo "mixed=$(mixed_label | sed 's/, / + /')"
    echo "log=$LOG"
    ;;
  config)
    # The settings as this script reads them. Doesn't talk to the monitor.
    echo "config file:  $CONF$([ -f "$CONF" ] || echo ' (not present, using defaults)')"
    echo "direct cable: $(source_name "$(source_code "$DIRECT")")"
    echo "dock:         $([ -n "$DOCK" ] && source_name "$(source_code "$DOCK")" || echo none)"
    echo "PC:           $(source_name "$(source_code "$PC")")"
    if [ "$WORK_MODE" = pbp ]; then
      echo "work:         split, left $(labeled $(( WORK_LEFT & 0xFF ))), right $(labeled $(( WORK_RIGHT & 0xFF )))"
    else
      echo "work:         full screen $(work_label)"
    fi
    echo "personal:     full screen $(personal_label)"
    echo "mixed:        $(mixed_label)"
    echo "writes:       work E3 $WORK_LEFT $WORK_RIGHT, mixed E3 $MIXED_LEFT $MIXED_RIGHT, 0x60 work ${WORK_INPUT:-unknown} personal ${PERSONAL_INPUT:-unknown}"
    ;;
  tag)
    require_cli; find_tag; echo "$TAG"
    ;;
  get)
    require_cli; find_tag; raw_get "$TAG" "${2:?usage: g95nc.sh get <vcp, e.g. 0x60>}"
    ;;
  set)
    require_cli; find_tag
    vcp_set "${2:?usage: g95nc.sh set <vcp> <value>}" "${3:?usage: g95nc.sh set <vcp> <value>}"
    ;;
  *)
    echo "usage: $(basename "$0") toggle | work | personal | mixed | park [mixed] | unpark | status | mode | config | labels | diag | tag | get <vcp> | set <vcp> <value>" >&2
    exit 2
    ;;
esac
