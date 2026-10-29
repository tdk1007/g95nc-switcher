# Changelog

## 0.1.0 (2026-10-29)

First public release.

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
