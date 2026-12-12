# g95nc.sh: the command-line script and SwiftBar menu

> This is the older, script-based version. Most people want the [app](../README.md). The script still works,
> and it shares its state with the app, so the two never switch at the same time.

One click in the Mac menu bar switches a **Samsung Odyssey Neo G9 57"** (model G95NC) between your
Mac in split screen and your PC full screen. No reaching for the joystick on the back of the monitor.

It sends standard monitor-control commands (DDC/CI) from the Mac over an HDMI cable, using
[BetterDisplay](https://github.com/waydabber/BetterDisplay)'s command-line tool, and shows a small
icon in the menu bar with [SwiftBar](https://github.com/swiftbar/SwiftBar).

| Mode | What the monitor shows (default wiring) |
|---|---|
| **Work** | Split screen (PBP): left = HDMI 1 (Mac through a dock), right = HDMI 2 (Mac, direct cable) |
| **Personal** | Full screen DisplayPort (the PC) |
| **Mixed** | Split screen: left = DisplayPort (PC), right = HDMI 1 (Mac through the dock) |
| **Toggle** | Personal → Work, anything else → Personal |

While the Mac isn't on screen, its monitor inputs are **parked** (unplugged in software), so your windows
and cursor stay on the laptop instead of on screens nobody can see. Back in Work they're plugged in again
and every window goes back to the exact spot it was in, usually about a second after you click.

A switch takes roughly **8–25 seconds**, mostly the monitor re-syncing and macOS re-adding the display.
The script reads the result back from the monitor and retries once if it didn't take.

Your wiring can be different. Tell the script which input is which in `~/.config/g95nc.conf`
(see [Configuration](#configuration)).

## What you need

- **Monitor:** Samsung Odyssey Neo G9 57" (G95NC / LS57CG95x).
  - The split screen needs **firmware 1009.2** or later. On 1008.2 the monitor ignores the split-screen
    commands; single-input switching still works (set `G95NC_WORK_MODE=single`).
    See [docs/HOW-IT-WORKS.md](../docs/HOW-IT-WORKS.md#firmware).
- **A Mac** with a **direct** cable to the monitor (USB-C/Thunderbolt to HDMI). Docks usually block
  DDC, so a Mac that only reaches the monitor through a dock can't send commands.
- **BetterDisplay** (app) and **betterdisplaycli**, plus **SwiftBar** for the menu bar.
  The installer gets all three with Homebrew. Parking uses BetterDisplay **Pro**'s soft-unplug; without
  Pro, set `G95NC_PARK=mirror` (or `off`).
- **Xcode Command Line Tools** (`xcode-select --install`): a small Swift helper that saves and restores
  the screen arrangement and windows is compiled on first use.
- To put windows back, macOS **Accessibility** permission for the app that runs the switch (SwiftBar,
  G9 Toggle, Terminal). macOS asks the first time you switch to Personal.
- A PC (or anything) on another input. It doesn't need any software: the Mac does all the switching.

Tested with: firmware 1008.2 and 1009.2, BetterDisplay 4.3.6, an Apple silicon MacBook Pro (macOS 26),
a Dell WD19TB dock on HDMI 1, a Windows PC on DisplayPort. Intel Macs haven't been tested.

## Quick start

1. Get the files into a permanent folder (not Downloads: the installer refuses temporary places), then
   open Terminal in it. With git:

   ```bash
   mkdir -p ~/Applications && git clone https://github.com/tdk1007/g95nc-switcher.git ~/Applications/g95nc-switcher
   ```

   ```bash
   cd ~/Applications/g95nc-switcher
   ```

   Or download the zip from the Releases page, unzip it, move the folder to `~/Applications`, and
   `cd` into it. All commands below run from that folder.
2. If your wiring isn't HDMI 1 = dock, HDMI 2 = direct cable, DisplayPort = PC, set up the config first:

   ```bash
   mkdir -p ~/.config && cp mac/g95nc.conf.example ~/.config/g95nc.conf && open -e ~/.config/g95nc.conf
   ```

3. Preview, then run the installer:

   ```bash
   mac/install.sh --dry-run
   ```

   ```bash
   mac/install.sh
   ```

   It installs the apps, adds the menu bar icon, starts SwiftBar at login, builds a one-click
   `~/Applications/G9 Toggle.app`, and ends with `g95nc.sh status`, which only reads from the monitor.
4. Click the menu bar icon and pick **Work**, **Personal**, **Mixed** or **Toggle**.

Step by step, including uninstall: [docs/SETUP-mac.md](../docs/SETUP-mac.md).

## Using it

- **Menu bar icon:** laptop = Work, desktop = Personal, split rectangle = Mixed, warning = the monitor
  didn't answer. It refreshes every 10 minutes and after every click.
- **One click / Spotlight:** `G9 Toggle.app` in `~/Applications` runs Toggle. Drag it to the Dock if you like.
- **Bring Mac windows back** in the menu (`unpark`) plugs the Mac's inputs back in without switching.
- **Terminal:**

  ```bash
  mac/g95nc.sh status
  ```

  Commands: `toggle`, `work`, `personal`, `mixed`, `park [mixed]`, `unpark`, `status`, `mode`, `config`,
  `labels`, `diag`, `tag`, `get <vcp>`, `set <vcp> <value>`. `config` and `labels` (the menu text) don't
  touch the monitor; `diag` saves a read-only snapshot for troubleshooting.
- **One at a time:** a second click while a switch is running is ignored ("Still switching").
- **Log:** `~/Library/Logs/g95nc.log` (millisecond timestamps). Failures also show a macOS notification.
- **Careful with `set`:** writing `0xF1`, `0xE7` or `0xE1` turned the split into a top/bottom layout that
  only a monitor power cycle fixed. See [docs/TROUBLESHOOTING.md](../docs/TROUBLESHOOTING.md).

## Configuration

Settings live in `~/.config/g95nc.conf` (a shell file of `NAME=value` lines) or environment variables.
Inputs are `hdmi1`, `hdmi2`, `hdmi3` or `dp`. Start from [mac/g95nc.conf.example](g95nc.conf.example).

| Setting | Default | Meaning |
|---|---|---|
| `G95NC_DIRECT` | `hdmi2` | The Mac's direct cable. All commands go out over it. |
| `G95NC_DOCK` | `hdmi1` | The Mac's second connection (e.g. a dock). Empty = none, and Work becomes full screen. |
| `G95NC_PC` | `dp` | The other computer. |
| `G95NC_WORK_MODE` | `pbp` (`single` with no dock) | `pbp` = split (firmware 1009.2+), `single` = the direct cable full screen. |
| `G95NC_WORK_LEFT` / `_RIGHT` | dock / direct | Work's panes, if you want them placed differently. |
| `G95NC_MIXED_LEFT` / `_RIGHT` | PC / dock | Mixed's panes. |
| `G95NC_WORK_INPUT` | direct | Work input in `single` mode. |
| `G95NC_PERSONAL_INPUT` | PC | Personal's input. |

Parking: `G95NC_PARK` (`disconnect`, the default, needs BetterDisplay Pro; `mirror` makes the inputs
mirror the laptop screen with the public macOS API; `off`), `G95NC_PARK_QUIET` (park once the displays
have been unchanged this long, default 1.5 s).

Advanced: `G95NC_SETTLE` (seconds between two pane changes, default 4), `G95NC_FEATURE` (`ddc` or `ddcAlt`),
`G95NC_TAG` (pin a BetterDisplay tagID), `G95NC_NOTIFY=0` (no notifications), `G95NC_LOG`, `G95NC_CONFIG`
(another config file), `BETTERDISPLAYCLI` (path to the CLI; found in `PATH`, `/usr/local/bin` or
`/opt/homebrew/bin` otherwise). The menu bar plugin takes `G95NC_SCRIPT` to point at another `g95nc.sh`.

Full-screen switching to **HDMI 3** needs a raw input code (`G95NC_PERSONAL_INPUT=0x..`), because its
code hasn't been verified on this monitor. HDMI 3 works as a split-screen pane.

## FAQ

**Can the PC switch the monitor instead?** Not yet. On the tested setup, DDC over DisplayPort 2.1 got no
reply from the PC. DisplayPort 1.4 works but limits the PC to 120 Hz. That's why the Mac sends the
commands. The probe scripts in [windows/](../windows/README.md) are a starting point.

**Why no picture-in-picture (PIP)?** Once PIP has been used, the monitor's "turn on split" command brings
PIP back instead of side-by-side, and no DDC command gets from PIP to side-by-side. If Work says
"Monitor remembered PIP", turn on PBP once with the joystick. See
[docs/TROUBLESHOOTING.md](../docs/TROUBLESHOOTING.md).

**Can I use keyboard shortcuts?** For full-screen inputs, yes, without this script: BetterDisplay can
bind input changes to hotkeys (Settings → Keyboard). Its input list shows this monitor's codes under
odd names: "DisplayPort 1" (15) is DisplayPort, "Composite 1 (Legacy)" (5) is HDMI 1 and
"Composite 2 (Legacy)" (6) is HDMI 2. Splits still need this script.

**Does it work with m1ddc or Lunar?** Not currently; it talks to `betterdisplaycli` only. A pull request
that adds another backend is welcome.

**Other Samsung monitors?** The split-screen codes (`0xE2`, `0xE3`) are specific to this model and
firmware. The input switch (`0x60`) is standard, but the values differ between monitors.

## More

- [docs/SETUP-mac.md](../docs/SETUP-mac.md): install, menu bar, moving the folder, uninstall
- [docs/HOW-IT-WORKS.md](../docs/HOW-IT-WORKS.md): the DDC codes, firmware differences, design choices
- [docs/TROUBLESHOOTING.md](../docs/TROUBLESHOOTING.md): no reply, PIP memory, windows, black or blurry halves, cables, timings
- [windows/README.md](../windows/README.md): experimental PC-side probe scripts
- [CHANGELOG.md](../CHANGELOG.md)

## Development

`tests/run.sh` runs the switcher against a simulated monitor (`tests/mock-betterdisplaycli`) and checks
every command it would send. It needs no monitor, doesn't start BetterDisplay, and runs with parking
and the display helper off, so it never touches your screens or windows.

```bash
tests/run.sh
```

After an intended behavior change, `tests/run.sh --update` rewrites `tests/expected.txt`; review the diff.
Please run `shellcheck mac/*.sh mac/swiftbar/*.sh tests/*.sh` too.

## Credits

The split-screen codes (`0xE2` layout, `0xE3` pane source) were decoded by
[mwd102/g95nc-ddc](https://github.com/mwd102/g95nc-ddc), whose issue tracker also documents the
firmware 1008.2 vs 1009.2 difference. [ema987/g95nc-ddc-app](https://github.com/ema987/g95nc-ddc-app)
is another app built on them. Thanks to [BetterDisplay](https://github.com/waydabber/BetterDisplay) and
[SwiftBar](https://github.com/swiftbar/SwiftBar).

Not affiliated with Samsung. Use at your own risk.

## License

[MIT](../LICENSE)
