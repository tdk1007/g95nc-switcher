#!/bin/bash
# Run g95nc.sh against a simulated monitor (tests/mock-betterdisplaycli) and compare every DDC write, the
# end state and the output with tests/expected.txt. No monitor, BetterDisplay or notifications involved.
#   tests/run.sh            run and diff
#   tests/run.sh --update   rewrite expected.txt from the current script
# G95NC_UNDER_TEST overrides the script path.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${G95NC_UNDER_TEST:-$HERE/../mac/g95nc.sh}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Fake sleep and pgrep so runs are instant and never start BetterDisplay. Parking and the display helper
# are off (G95NC_PARK=off, G95NC_HELPER=none) so nothing touches the real screens or windows.
mkdir -p "$WORK/bin" "$WORK/home"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/sleep"
printf '#!/bin/sh\nexit 0\n' > "$WORK/bin/pgrep"
chmod +x "$WORK/bin/sleep" "$WORK/bin/pgrep"

# States: E3 sources 0 HDMI 1, 1 HDMI 2, 16 DP.
PERSONAL='TAG=20 LAYOUT=0x3900 MAIN=16 LEFT=16 RIGHT=1 LASTPIP=0'
WORK_SPLIT='TAG=16 LAYOUT=0x3901 MAIN=0 LEFT=0 RIGHT=1 LASTPIP=0'
MIXED='TAG=16 LAYOUT=0x3901 MAIN=16 LEFT=16 RIGHT=0 LASTPIP=0'
SINGLE_HDMI2='TAG=20 LAYOUT=0x3900 MAIN=1 LEFT=1 RIGHT=0 LASTPIP=0'
REMEMBERS_PIP='TAG=20 LAYOUT=0x390E MAIN=16 LEFT=16 RIGHT=1 LASTPIP=1'

# name | start state | env (space-separated VAR=value) | command
CASES=(
  "personal->work|$PERSONAL||work"
  "personal->toggle|$PERSONAL||toggle"
  "personal->mixed|$PERSONAL||mixed"
  "work->personal|$WORK_SPLIT||personal"
  "work->toggle|$WORK_SPLIT||toggle"
  "work->mixed|$WORK_SPLIT||mixed"
  "work->work|$WORK_SPLIT||work"
  "mixed->work|$MIXED||work"
  "mixed->personal|$MIXED||personal"
  "mixed->toggle|$MIXED||toggle"
  "single: personal->work|$PERSONAL|G95NC_WORK_MODE=single|work"
  "single: hdmi2->personal|$SINGLE_HDMI2|G95NC_WORK_MODE=single|personal"
  "remembers PIP->work|$REMEMBERS_PIP||work"
  "status personal|$PERSONAL||status"
  "status work|$WORK_SPLIT||status"
  "status mixed|$MIXED||status"
  "mode mixed|$MIXED||mode"
  "custom panes hdmi2 left, hdmi1 right|$PERSONAL|G95NC_WORK_LEFT=hdmi2 G95NC_WORK_RIGHT=hdmi1|work"
  "raw E3 values still accepted|$PERSONAL|G95NC_WORK_LEFT=0x0001 G95NC_WORK_RIGHT=0x0100|work"
  "no dock: work is the direct cable full screen|$PERSONAL|G95NC_DOCK=|work"
  "rewired: direct hdmi1, dock hdmi2|$PERSONAL|G95NC_DIRECT=hdmi1 G95NC_DOCK=hdmi2|work"
  "bad setting stops before any write|$PERSONAL|G95NC_PC=vga|personal"
  "hdmi3 full screen needs a raw code|$PERSONAL|G95NC_PERSONAL_INPUT=hdmi3|personal"
)

run_case() {
  local name="$1" state="$2" env="$3" cmd="$4" rc
  rm -f "$WORK/state" "$WORK/writes" "$WORK/log"
  # shellcheck disable=SC2086  # one VAR=value per line
  printf '%s\n' $state > "$WORK/state"
  echo "## $name"
  # shellcheck disable=SC2086  # $env is a list of VAR=value words
  env -i PATH="$WORK/bin:/usr/bin:/bin" HOME="$WORK/home" MOCK_DIR="$WORK" \
    BETTERDISPLAYCLI="$HERE/mock-betterdisplaycli" G95NC_LOG="$WORK/log" G95NC_SETTLE=0 G95NC_NOTIFY=0 \
    G95NC_PARK=off G95NC_HELPER=none \
    $env "$SCRIPT" "$cmd" > "$WORK/out" 2>/dev/null
  rc=$?
  [ -f "$WORK/writes" ] && cat "$WORK/writes"
  sed 's/^/out: /' "$WORK/out"
  [ "$rc" -ne 0 ] && grep -v '^.\{23\} set ' "$WORK/log" 2>/dev/null | grep -vE '^.{23} (start |done |input reads|panes read back|monitor back|reinitialized)' | tail -n 1 | cut -c25- | sed 's/^/fail: /'
  echo "exit $rc, end: $(tr '\n' ' ' < "$WORK/state" | sed 's/ LASTPIP=[01] $//')"
  echo
}

for c in "${CASES[@]}"; do
  IFS='|' read -r name state env cmd <<< "$c"
  run_case "$name" "$state" "$env" "$cmd"
done > "$WORK/actual"

if [ "${1:-}" = --update ]; then
  cp "$WORK/actual" "$HERE/expected.txt"
  echo "Wrote $HERE/expected.txt"
elif diff -u "$HERE/expected.txt" "$WORK/actual"; then
  echo "All ${#CASES[@]} cases match."
else
  echo "Mismatch (see diff above)." >&2
  exit 1
fi
