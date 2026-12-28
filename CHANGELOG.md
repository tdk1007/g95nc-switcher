# Changelog

## 0.3.0 (2026-12-28)

A native Mac app replaces the script and the SwiftBar menu. The script is still in `mac/`.

- **Menu bar app** with a Settings window: which computer is on which input, your own modes, scenes
  (a mode plus a Shortcut, an app or a command), a system-wide toggle shortcut, Open at login.
- **`g9` command-line tool** inside the app, with the same commands and a simulated monitor (`--mock`).
- **Automatic switching** (off by default) when the Mac or the PC wakes or starts, with a countdown you can
  cancel.
- **Safe by default:** it won't switch until you've set what's plugged in where, never writes to a monitor
  of another model or when two of these monitors are connected, and refuses the codes known to glitch this
  one.
- **`g95nc://` links are off by default**, and a link to a scene always asks first.
- **Diagnostics for bug reports** leave out serial numbers, full display ids, web addresses and names.
- **Experimental:** talking to the monitor through macOS directly, without BetterDisplay.
- Fixed in the script too: "connect all displays" used a BetterDisplay command that fails.

## 0.2.0 (2026-11-20)

- **Parking:** Personal unplugs the Mac's monitor inputs in software (BetterDisplay Pro; or mirror them
  with `G95NC_PARK=mirror`), Mixed the direct cable, so windows and the cursor stay on the laptop. Work
  plugs them back in. New commands `park [mixed]` and `unpark`, and a "Bring Mac windows back" menu item.
- **Windows go back where they were:** a Swift helper (`mac/displays/g95nc-displays.swift`, compiled on
  first use) saves the screen arrangement and windows before leaving Work and restores them the moment
  the screens are back, then undoes any window macOS moves. Needs Accessibility permission.
- **Faster:** waits on macOS re-adding the display instead of BetterDisplay's tag list, polls every 0.5 s,
  stops waiting after the last pane write as soon as it reads back. Work's windows are typically back
  about a second after the click (was about 20 s).
- **Works with the Mac's screens asleep or locked:** a switch wakes them first and keeps them awake while
  it runs (DDC gets no reply from a sleeping Mac).
- **Unpark checks the inputs really came back** before forgetting them; if one is still unplugged it
  tries "connect all displays", then stops with a message and keeps the record (before, a silent failure
  left the inputs unplugged with no record).
- **More reliable:** one switch at a time (lock); reinitializes the direct cable's connection after Work
  (a pane sometimes stayed black); parks inputs that reappear right after parking; warns when an input
  didn't come back after unparking.
- **Diagnostics:** detects a dock input that came back without an EDID (low resolution, "Non-PnP"),
  notifies, and saves a snapshot to `~/Library/Logs/g95nc-diag/`; `diag` takes one by hand.
- Log lines have millisecond timestamps, plus `start`/`done (N s)` per switch.
- `G9 Toggle.app` gets its own icon (`mac/icon/`).
- `arduino/`: experimental hardware button box (not working yet).

## 0.1.0 (2026-10-29)

First version.

- `mac/g95nc.sh`: Work (Mac, side-by-side split or full screen), Personal (PC full screen), Mixed
  (PC left, Mac right) and Toggle for the Samsung Odyssey Neo G9 57" (G95NC) over DDC/CI, through
  BetterDisplay's CLI. Reads the result back and retries once; finds the BetterDisplay connection that
  answers DDC on its own, including after macOS re-adds the monitor.
- Wiring is configurable (`G95NC_DIRECT`, `G95NC_DOCK`, `G95NC_PC` in `~/.config/g95nc.conf`); see
  `mac/g95nc.conf.example`. Older raw-code settings (`G95NC_WORK_LEFT=0x0000` and so on) still work.
- New commands: `config` (show the settings without touching the monitor) and `labels` (menu text).
- SwiftBar menu bar plugin, icon only; menu text follows the wiring.
- `mac/install.sh` with `--dry-run` and `--uninstall`.
- `tests/run.sh`: runs the switcher against a simulated monitor, no hardware needed.
- `windows/`: experimental PowerShell DDC probe scripts and two VCP scans.
