#!/bin/bash
# Switch a Samsung Odyssey Neo G9 57" (G95NC) between modes over DDC/CI using BetterDisplay's CLI:
#   work      the Mac. Default (G95NC_WORK_MODE=pbp): PBP split, left = the dock, right = the direct cable.
#             G95NC_WORK_MODE=single: the direct cable full screen.
#   personal  split off, the PC full screen
#   mixed     PBP split, left = the PC, right = the Mac via the dock
#   toggle    work if the PC is full screen, personal otherwise (mixed counts as "otherwise")
# Other commands: status, mode, config, labels, tag, get <vcp>, set <vcp> <value>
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

VAL=""                                       # result of the last vcp_read
LAST_V=""; LAST_C=""                         # last accepted reply and its code, to spot stale echoes
LAYOUT=""; PANES=""                          # E2 and E3 as read by pbp_read (decimal, empty if unknown)

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG" >&2; }

notify() {
  [ "$NOTIFY" = 0 ] && return
  /usr/bin/osascript -e "display notification \"$1\" with title \"G95NC\"" >/dev/null 2>&1 || true
}

fail() { log "$1"; notify "$1"; exit 1; }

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
vcp_read() {
  local vcp="$1" check="${2:-}" v _
  VAL=""
  for _ in 1 2 3 4; do
    v="$(parse_value "$(raw_get "$TAG" "$vcp")")"
    if [ -n "$v" ] && ! { [ "$v" = "$LAST_V" ] && [ "$vcp" != "$LAST_C" ]; } \
       && { [ -z "$check" ] || "$check" "$v"; }; then
      VAL="$v"; LAST_V="$v"; LAST_C="$vcp"
      return 0
    fi
    sleep 1
  done
  return 1
}

g95nc_tags() {
  # The monitor shows up once per connected HDMI cable; only the direct cable answers DDC (the dock blocks it).
  # The identifiers come back as pretty-printed JSON objects separated by "},{".
  "$CLI" get --identifiers 2>/dev/null | tr -d '\n' | sed 's/},{/}\
{/g' | grep -i 'G95NC' | grep -oE '"tagID" *: *"[0-9]+"' | grep -oE '[0-9]+'
}

# The tags on one line, to compare before and after a layout change.
tag_list() { g95nc_tags | paste -sd ' ' -; }

# Set TAG to the G95NC connection that answers DDC, and CUR to its input reading. Returns 1 if none does.
try_find_tag() {
  local t
  for t in $(g95nc_tags); do
    TAG="$t"
    if vcp_read 0x60 valid_input; then CUR="$VAL"; return 0; fi
  done
  TAG=""
  return 1
}

find_tag() {
  [ -n "$TAG" ] && return
  try_find_tag && return
  fail "No G95NC connection answers DDC (tags: $(tag_list)). Is the direct $(source_name "$(source_code "$DIRECT")") cable plugged in?"
}

# After a layout change macOS drops and re-adds the monitor under new tagIDs (takes ~10 s). Wait for the
# tag list to change, then for the new connection to answer.
retag() {
  local before="$1" _
  for _ in $(seq 1 20); do
    sleep 2
    [ "$(tag_list)" != "$before" ] && break
  done
  TAG=""; LAST_V=""; LAST_C=""
  for _ in $(seq 1 10); do
    sleep 2
    try_find_tag && return 0
  done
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
  local before
  before="$(tag_list)"
  vcp_set 0xE2 "$1"
  retag "$before"
}

# Write the main input, then poll until the monitor reports it (it re-syncs for a few seconds after each
# switch and answers late or not at all meanwhile). One rewrite if it never shows up.
set_input() {
  local want got try _
  want="$(canon $(( $1 )))"
  if [ "$(canon "$CUR")" = "$want" ]; then log "already on $(input_name "$CUR")"; return 0; fi
  for try in 1 2; do
    vcp_set 0x60 "$1"
    for _ in 1 2 3 4 5 6 7 8; do
      sleep 1.5
      got=""; vcp_read 0x60 valid_input && got="$VAL"
      [ "$(canon "$got")" = "$want" ] && return 0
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
    # Moving a source to the other pane while it's still showing there may be refused, so when the new
    # left source is what the right pane shows now, set the right pane first.
    first=left
    [ -n "$PANES" ] && [ $(( PANES & 0xFF )) -eq $(( left & 0xFF )) ] && first=right
    if [ "$first" = right ]; then
      vcp_set 0xE3 "$right"; sleep "$SETTLE"
      vcp_set 0xE3 "$left"; sleep "$SETTLE"
    else
      if [ -z "$PANES" ] || [ $(( PANES >> 8 )) -ne $(( left & 0xFF )) ]; then
        vcp_set 0xE3 "$left"; sleep "$SETTLE"
      fi
      if [ -z "$PANES" ] || [ $(( PANES & 0xFF )) -ne $(( right & 0xFF )) ]; then
        vcp_set 0xE3 "$right"; sleep "$SETTLE"
      fi
    fi
    pbp_read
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

case "${1:-}" in
  toggle|work|mixed|personal|status|mode|config|labels) resolve ;;
esac

case "${1:-}" in
  toggle)
    require_cli; find_tag
    if [ "$(current_mode)" = personal ]; then exec "$0" work; else exec "$0" personal; fi
    ;;
  work)
    require_cli; find_tag
    if [ "$WORK_MODE" = pbp ]; then
      log "-> WORK (pbp): layout $WORK_LAYOUT, left $WORK_LEFT, right $WORK_RIGHT"
      split_panes "$WORK_LEFT" "$WORK_RIGHT" Work
      notify "Work mode ($(work_label))"
    else
      need_input WORK_INPUT "$WORK_INPUT_SET"
      log "-> WORK: input $WORK_INPUT"
      pbp_read
      is_split && layout_set 0x00
      set_input "$WORK_INPUT" || fail "Work: monitor didn't switch (see $LOG)"
      notify "Work mode ($(work_label))"
    fi
    ;;
  mixed)
    require_cli; find_tag
    log "-> MIXED: left $MIXED_LEFT, right $MIXED_RIGHT"
    split_panes "$MIXED_LEFT" "$MIXED_RIGHT" Mixed
    notify "$(mixed_label)"
    ;;
  personal)
    require_cli; find_tag
    need_input PERSONAL_INPUT "$PERSONAL_INPUT_SET"
    log "-> PERSONAL: input $PERSONAL_INPUT"
    pbp_read
    is_split && layout_set 0x00
    set_input "$PERSONAL_INPUT" || fail "Personal: monitor didn't switch (see $LOG)"
    notify "Personal mode ($(personal_label))"
    ;;
  status)
    require_cli; find_tag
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
    ;;
  mode)
    # One word for the menu bar: work, personal, mixed or unknown.
    require_cli; try_find_tag
    current_mode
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
    echo "usage: $(basename "$0") toggle | work | personal | mixed | status | mode | config | labels | tag | get <vcp> | set <vcp> <value>" >&2
    exit 2
    ;;
esac
