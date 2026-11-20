#!/bin/bash
# Recover a 32U4 board (Pro Micro/Leonardo clone) whose sketch doesn't show up on USB: builds the sketch,
# then waits up to 20 min for a bootloader (tap RST to GND once, or twice quickly) and flashes it at once.
# Sketch PID 8036 -> just reports. 9203/9207 are 8 MHz bootloaders (3.3V boards) -> 8 MHz build.
shopt -s nullglob
DIR="$(cd "$(dirname "$0")" && pwd)"; B="${TMPDIR:-/tmp}/g95nc-32u4"
AD=$(ls -d ~/Library/Arduino15/packages/arduino/tools/avrdude/* | tail -1)
arduino-cli compile --fqbn arduino:avr:leonardo --output-dir "$B/16" "$DIR/g95nc_buttons" >/dev/null || exit 1
arduino-cli compile --fqbn arduino:avr:LilyPadUSB --output-dir "$B/8" "$DIR/g95nc_buttons" >/dev/null || exit 1
echo "waiting for the board..."
for i in $(seq 1 4800); do
  p=(/dev/cu.usbmodem*)
  if [ ${#p[@]} -gt 0 ]; then
    ids=$(ioreg -p IOUSB -l -w0 | awk '/"idVendor"|"idProduct"/ {printf "%s=%x ", $2, $NF}')
    echo "FOUND ${p[0]} $ids"
    case "$ids" in
      *'"idProduct"=8036'*) echo "sketch is running"; exit 0 ;;
      *'"idProduct"=9203'*|*'"idProduct"=9207'*) hex="$B/8/g95nc_buttons.ino.hex"; echo "8 MHz bootloader" ;;
      *) hex="$B/16/g95nc_buttons.ino.hex"; echo "bootloader, flashing 16 MHz" ;;
    esac
    "$AD/bin/avrdude" -C "$AD/etc/avrdude.conf" -p atmega32u4 -c avr109 -P "${p[0]}" -b 57600 -D -U flash:w:"$hex":i 2>&1 | tail -6
    echo "flash exit ${PIPESTATUS[0]}"
    sleep 4; ls /dev/cu.usbmodem* 2>/dev/null; ioreg -p IOUSB -l -w0 | awk '/"idProduct"/ {printf "%x ", $NF}'; echo
    exit 0
  fi
  sleep 0.25
done
echo "nothing after 20 min"
